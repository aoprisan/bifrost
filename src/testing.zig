//! Test helpers for applications: drive operations through the real request pipeline
//! (decode, store transaction, plan/commit, idempotency, envelope) against an
//! in-memory database, without a socket, on a simulated `Io` (`host.Sim`): the clock
//! moves only through `advance`, entropy comes from the seed (`zig build test
//! -Dsim-seed=N`, or `bifrost test --sim`), and file or network I/O fails.
//!
//! ```zig
//! test "invoice.create plans without applying" {
//!     var h = try bf.testing.Harness(ops.all).init(std.testing.allocator);
//!     defer h.deinit();
//!     const r = try h.call("invoice.create", .{ .customer_id = "cus_x", .lines = .{} }, .{ .mode = .plan, .key = "t1" });
//!     try std.testing.expectEqualStrings("customer_not_found", r.errorCode().?);
//!     try std.testing.expectEqual(@as(usize, 0), try h.recordCount());
//! }
//! ```

const std = @import("std");
const host = @import("bifrost_host");
const root = @import("root.zig");
const build_options = @import("build_options");

/// The seed every Harness starts from (`-Dsim-seed=N`; 0 by default).
pub const sim_seed: u64 = build_options.sim_seed;

pub const CallOptions = struct {
    mode: host.Mode = .live,
    /// The Idempotency-Key header.
    key: ?[]const u8 = null,
    /// A bearer credential (`ctx.issueCredential`), sent as `Authorization: Bearer`.
    token: ?[]const u8 = null,
};

/// One response, parsed.
pub const Reply = struct {
    status: u16,
    body: []const u8,
    envelope: std.json.ObjectMap,
    replayed: bool,

    /// `data` on success, null on failure.
    pub fn data(r: Reply) ?std.json.Value {
        return r.envelope.get("data");
    }

    /// `error.code` on failure, null on success.
    pub fn errorCode(r: Reply) ?[]const u8 {
        const e = r.envelope.get("error") orelse return null;
        return e.object.get("code").?.string;
    }

    /// `plan` in plan mode.
    pub fn plan(r: Reply) ?std.json.ObjectMap {
        const p = r.envelope.get("plan") orelse return null;
        return p.object;
    }
};

pub const RequestOptions = struct {
    /// The request body (JSON), if any.
    body: []const u8 = "",
    /// The Idempotency-Key header.
    key: ?[]const u8 = null,
    /// A bearer credential, sent as `Authorization: Bearer`.
    token: ?[]const u8 = null,
    /// More request headers, lowercase names: `&.{.{ "x-country", "RO" }}`.
    headers: []const [2][]const u8 = &.{},
};

/// Request headers for `host.Request.headers`, from name/value pairs.
const PairHeaders = struct {
    pairs: []const [2][]const u8,
    fn get(ctx: *const anyopaque, name: []const u8) ?[]const u8 {
        const h: *const PairHeaders = @ptrCast(@alignCast(ctx));
        for (h.pairs) |p| if (std.ascii.eqlIgnoreCase(p[0], name)) return p[1];
        return null;
    }
    fn make(arena: std.mem.Allocator, token: ?[]const u8, more: []const [2][]const u8) !?host.Headers {
        if (token == null and more.len == 0) return null;
        var pairs: std.ArrayList([2][]const u8) = .empty;
        if (token) |t| try pairs.append(arena, .{ "authorization", try std.fmt.allocPrint(arena, "Bearer {s}", .{t}) });
        try pairs.appendSlice(arena, more);
        const h = try arena.create(PairHeaders);
        h.* = .{ .pairs = pairs.items };
        return .{ .ctx = h, .get = get };
    }
};

/// One answer of `Harness.request` (a REST route answers in plain HTTP, not the
/// envelope).
pub const RestReply = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8,
    headers: []const host.Header,
    replayed: bool,
    arena: std.mem.Allocator,

    /// The value of response header `name` (case-insensitive), or null.
    pub fn header(r: RestReply, name: []const u8) ?[]const u8 {
        for (r.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }

    /// The body parsed as JSON (null for an empty body).
    pub fn json(r: RestReply) !?std.json.Value {
        if (r.body.len == 0) return null;
        return try std.json.parseFromSliceLeaky(std.json.Value, r.arena, r.body, .{});
    }

    /// The problem's `code` for an `application/problem+json` answer, else null.
    pub fn errorCode(r: RestReply) !?[]const u8 {
        if (!std.mem.eql(u8, r.content_type, "application/problem+json")) return null;
        const v = (try r.json()) orelse return null;
        return if (v.object.get("code")) |c| c.string else null;
    }
};

/// A test app serving `ops` (same tuple as `bifrost.serve`) on a private in-memory
/// store. All replies live until `deinit`.
pub fn Harness(comptime ops: anytype) type {
    return struct {
        const Self = @This();
        const table = root.routes(ops);

        arena_state: std.heap.ArenaAllocator,
        store: host.Store,
        sim: host.Sim,
        /// Set to test cost budgets as `serve` would apply them; calls are charged to
        /// `caller`.
        cost_budget: ?host.CostBudget = null,
        caller: ?[]const u8 = null,
        /// `ServeOptions.context_headers` for ops with `.context`.
        context_headers: []const []const u8 = &.{},
        stubs: std.ArrayList(Stub) = .empty,
        /// Every outside call that reached a stub, in order (plan mode calls none).
        external_calls: std.ArrayList(ExternalCall) = .empty,
        /// The live channel as `serve` would run it (`ServeOptions.live`), for
        /// `connect`; set before the first `connect`.
        live: ?host.live.Options = null,
        /// `ServeOptions.trace` and `not_found`, as `serve` applies them.
        trace_mode: host.TraceMode = .all,
        not_found: host.NotFound = .agent,
        hub: ?*host.live.Hub = null,
        clients: std.ArrayList(*host.live.Outbox) = .empty,
        schedule: [table.len]host.Scheduled = @splat(.{}),

        const Stub = struct { name: []const u8, call: *const fn (std.mem.Allocator, []const u8) anyerror![]const u8 };
        pub const ExternalCall = struct { service: []const u8, request: []const u8, key: []const u8 };

        /// Answer calls to outside service `E` with `f` instead of the real service (a
        /// Harness has no network). Without a stub, a call fails with `ExternalFailed`.
        pub fn stub(h: *Self, comptime E: type, comptime f: fn (E.Request) anyerror!E.Response) !void {
            const Wrap = struct {
                fn call(arena_: std.mem.Allocator, body: []const u8) anyerror![]const u8 {
                    const typed = try std.json.parseFromSliceLeaky(E.Request, arena_, body, .{ .allocate = .alloc_always });
                    return std.json.Stringify.valueAlloc(arena_, try f(typed), .{});
                }
            };
            try h.stubs.append(h.arena(), .{ .name = E.name, .call = Wrap.call });
        }

        fn callStub(ctx: ?*const anyopaque, req: host.ExternalRequest) anyerror![]const u8 {
            const h: *Self = @ptrCast(@alignCast(@constCast(ctx.?)));
            for (h.stubs.items) |st| if (std.mem.eql(u8, st.name, req.service)) {
                try h.external_calls.append(h.arena(), .{
                    .service = try h.arena().dupe(u8, req.service),
                    .request = try h.arena().dupe(u8, req.request),
                    .key = try h.arena().dupe(u8, req.key),
                });
                return st.call(req.arena, req.request);
            };
            return error.NoStub;
        }

        /// The app as `serve` would run it, on this Harness's store, clock and stubs.
        fn hostApp(h: *Self) host.App {
            return .{
                .io = h.io(),
                .routes = &table,
                .store = &h.store,
                .cost_budget = h.cost_budget,
                .externals = .{ .ctx = h, .call = callStub },
                .context_headers = h.context_headers,
                .live = h.live,
                .hub = h.hub,
                .trace = h.trace_mode,
                .not_found = h.not_found,
            };
        }

        /// Writes as an app task makes them (`Task.feed`), on this Harness's store and
        /// clock; `publish` reaches clients from `connect`.
        pub fn feed(h: *Self) root.Feed {
            return .{ .host = .{ .io = h.io(), .gpa = h.arena_state.child_allocator, .store = &h.store, .hub = h.hub } };
        }

        /// A connection on the live channel (`live` must be set): `on_connect` runs
        /// with `query` (`"symbols=AAPL"`), `send` runs commands, `messages` takes what
        /// it was sent.
        pub fn connect(h: *Self, query: []const u8) !LiveClient {
            const l = h.live orelse return error.NoLiveChannel;
            const gpa = h.arena_state.child_allocator;
            if (h.hub == null) {
                const hub = try h.arena().create(host.live.Hub);
                hub.* = .init(h.io(), gpa, l);
                h.hub = hub;
            }
            const box = try h.arena().create(host.live.Outbox);
            box.* = .{ .io = h.io(), .gpa = gpa };
            try h.clients.append(h.arena(), box);
            const conn = try h.hub.?.join("", box.sink());
            const app = h.hostApp();
            app.liveOpened(gpa, conn, "", query);
            return .{ .h = h, .box = box, .conn = conn };
        }

        /// A test's live-channel connection (`connect`).
        pub const LiveClient = struct {
            h: *Self,
            box: *host.live.Outbox,
            conn: *host.live.Hub.Conn,

            /// Send a text frame (a command, `{"op": ...}`).
            pub fn send(c: LiveClient, frame: []const u8) void {
                const app = c.h.hostApp();
                app.liveCommand(c.h.arena_state.child_allocator, c.conn, "", frame);
            }

            /// The messages sent to this connection since the last call, parsed.
            pub fn messages(c: LiveClient) ![]const std.json.Value {
                const got = c.box.take();
                const gpa = c.h.arena_state.child_allocator;
                defer {
                    for (got) |m| gpa.free(m);
                    gpa.free(got);
                }
                const out = try c.h.arena().alloc(std.json.Value, got.len);
                for (got, out) |m, *v| v.* = try std.json.parseFromSliceLeaky(std.json.Value, c.h.arena(), try c.h.arena().dupe(u8, m), .{});
                return out;
            }

            /// The close code the server sent (1009 for a frame over `max_message`), or 0.
            pub fn closeCode(c: LiveClient) u16 {
                return c.box.close_code.load(.acquire);
            }

            /// Send throttled messages whose window passed (the server's clock does).
            pub fn flush(c: LiveClient) void {
                c.h.hub.?.flush();
            }
        };

        pub fn init(gpa: std.mem.Allocator) !Self {
            return .{ .arena_state = .init(gpa), .store = try host.Store.open(":memory:"), .sim = .init(sim_seed) };
        }

        /// Move the simulated clock forward, e.g. past a plan's expiry.
        pub fn advance(h: *Self, ns: i96) void {
            h.sim.advance(ns);
        }

        /// The simulated Io the app runs on.
        pub fn io(h: *Self) std.Io {
            return h.sim.io();
        }

        pub fn deinit(h: *Self) void {
            if (h.hub) |hub| hub.deinit();
            for (h.clients.items) |b| b.deinit();
            h.store.close();
            h.arena_state.deinit();
        }

        pub fn arena(h: *Self) std.mem.Allocator {
            return h.arena_state.allocator();
        }

        /// Call op `name` with `input` serialised as JSON.
        /// An empty `.{}` (a zero-length tuple, which std.json writes as `[]`) sends `{}`.
        pub fn call(h: *Self, name: []const u8, input: anytype, opts: CallOptions) !Reply {
            const T = @TypeOf(input);
            if (@typeInfo(T) == .@"struct" and @typeInfo(T).@"struct".is_tuple and @typeInfo(T).@"struct".field_names.len == 0)
                return h.callRaw(name, "{}", opts);
            return h.callRaw(name, try std.json.Stringify.valueAlloc(h.arena(), input, .{}), opts);
        }

        /// Call op `name` with a raw body.
        pub fn callRaw(h: *Self, name: []const u8, body: []const u8, opts: CallOptions) !Reply {
            const path = try std.fmt.allocPrint(h.arena(), "/op/{s}", .{name});
            const query = if (opts.mode == .plan) "mode=plan" else "";
            return h.envelopeRequestAs(.POST, path, query, body, opts.key, opts.token);
        }

        /// Send a plain HTTP request to the app's REST routes (`.http` bindings) or any
        /// other path: `h.request(.GET, "/invoices/inv_1?fields=status", .{})`. The path
        /// may carry a query after `?`. Returns the status, headers and body as sent.
        pub fn request(h: *Self, method: host.Request.Method, target: []const u8, opts: RequestOptions) !RestReply {
            const q = std.mem.indexOfScalar(u8, target, '?');
            const app = h.hostApp();
            const res = app.handle(h.arena(), .{
                .method = method,
                .path = if (q) |i| target[0..i] else target,
                .query = if (q) |i| target[i + 1 ..] else "",
                .body = opts.body,
                .idempotency_key = opts.key,
                .caller = h.caller,
                .headers = try PairHeaders.make(h.arena(), opts.token, opts.headers),
            });
            return .{ .status = res.status, .body = res.body, .content_type = res.content_type, .headers = res.headers, .replayed = res.replayed, .arena = h.arena() };
        }

        /// Commit a plan reply made with `key`.
        pub fn commit(h: *Self, name: []const u8, planned: Reply, key: []const u8) !Reply {
            const token = planned.plan().?.get("commit_token").?.string;
            const body = try std.fmt.allocPrint(h.arena(), "{{\"commit_token\":\"{s}\"}}", .{token});
            const path = try std.fmt.allocPrint(h.arena(), "/op/{s}/commit", .{name});
            return h.send(path, "", body, key);
        }

        /// Run a replay fixture: a JSON document
        /// `{"calls":[{"op","input","mode"?,"key"?,"expect":{"status","code"?,"replayed"?}}]}`.
        /// `mode` is `live` (default), `plan`, or `commit` (commits the previous
        /// call's plan with that call's key). `code` is the expected `error.code`, or
        /// null for success. Fails with error.ReplayMismatch naming the call.
        pub fn replay(h: *Self, fixture: []const u8) !void {
            const doc = try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), fixture, .{});
            var last: ?Reply = null;
            var last_key: ?[]const u8 = null;
            for (doc.object.get("calls").?.array.items, 0..) |c, i| {
                const o = c.object;
                const name = o.get("op").?.string;
                const key: ?[]const u8 = if (o.get("key")) |k| switch (k) {
                    .string => |s| s,
                    else => null,
                } else null;
                const mode = if (o.get("mode")) |m| m.string else "live";
                const r = if (std.mem.eql(u8, mode, "commit"))
                    try h.commit(name, last orelse return error.ReplayMismatch, last_key orelse return error.ReplayMismatch)
                else
                    try h.callRaw(name, try std.json.Stringify.valueAlloc(h.arena(), o.get("input") orelse std.json.Value{ .object = .empty }, .{}), .{
                        .mode = if (std.mem.eql(u8, mode, "plan")) .plan else .live,
                        .key = key,
                    });
                const expect = o.get("expect").?.object;
                const want_status: u16 = @intCast(expect.get("status").?.integer);
                const want_code: ?[]const u8 = if (expect.get("code")) |v| switch (v) {
                    .string => |s| s,
                    else => null,
                } else null;
                const code_ok = if (expect.get("code") == null) true else if (want_code) |w|
                    (if (r.errorCode()) |got| std.mem.eql(u8, got, w) else false)
                else
                    r.errorCode() == null;
                const replayed_ok = if (expect.get("replayed")) |v| v.bool == r.replayed else true;
                if (r.status != want_status or !code_ok or !replayed_ok) {
                    std.debug.print("replay call {d} ({s} {s}): expected status {d}, got {d}: {s}\n", .{ i, mode, name, want_status, r.status, r.body });
                    return error.ReplayMismatch;
                }
                last = r;
                last_key = key;
            }
        }

        /// Records stored, across all tables.
        pub fn recordCount(h: *Self) !usize {
            return h.store.recordCount();
        }

        /// The recorded trace of a reply (`GET /_agent/trace/{id}`, the contract's
        /// document), or null when none was kept. Read as the operator, so a call made
        /// with a credential needs none here.
        pub fn trace(h: *Self, r: Reply) !?Reply {
            const id = r.envelope.get("trace").?.string;
            return h.operatorDoc(try h.hostApp().traceDoc(h.arena(), id, .contract));
        }

        /// The replay record of a reply (`GET /_agent/trace/{id}/replay`), or null when
        /// none was kept (only calls whose handler ran have one).
        pub fn replayRecord(h: *Self, r: Reply) !?Reply {
            const id = r.envelope.get("trace").?.string;
            return h.operatorDoc(try h.hostApp().traceDoc(h.arena(), id, .replay));
        }

        /// Replay a recorded trace (the JSON of `GET /_agent/trace/{id}/replay`, e.g. saved from
        /// production into a fixture) against this app's ops: the store holds exactly
        /// what the trace read, and the decision must come out the same. Fails with
        /// error.TraceDiverged, printing both decisions, when it does not.
        pub fn replayTrace(h: *Self, trace_json: []const u8) !void {
            const r = try host.replay(h.io(), &table, h.arena(), trace_json);
            if (!r.same) {
                std.debug.print("trace replay diverged\n  recorded: {s}\n  replayed: {s}\n", .{ r.recorded, r.replayed });
                return error.TraceDiverged;
            }
        }

        /// Decide the approval a 202 `approval_required` reply points to, as a human
        /// would with `<app> approvals approve|reject`. Returns the approval document;
        /// once approved, its `response` is the call's envelope.
        pub fn decide(h: *Self, waiting: Reply, yes: bool, reason: ?[]const u8) !Reply {
            const url = (waiting.envelope.get("approval") orelse return error.NoApproval).string;
            const id = url[std.mem.lastIndexOfScalar(u8, url, '/').? + 1 ..];
            const app = h.hostApp();
            const doc = try app.decide(h.arena(), id, yes, reason);
            const v = try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), doc, .{});
            return .{ .status = 200, .body = doc, .envelope = v.object, .replayed = false };
        }

        /// `decide(waiting, true, null)`. Retry the call with the same Idempotency-Key to
        /// get its result with the real HTTP status, as an agent would.
        pub fn approve(h: *Self, waiting: Reply) !Reply {
            return h.decide(waiting, true, null);
        }

        /// Run every queued job now, as the server's worker would, and return how many
        /// ran. Jobs never run on their own in a Harness, so a test sees `queued` until
        /// it calls this.
        pub fn runJobs(h: *Self) !usize {
            const app = h.hostApp();
            return app.runJobs(h.arena_state.child_allocator);
        }

        /// Call every op with `.every_ms` whose interval has not had its call yet, as the
        /// server does, and return how many changed something. They never run on their
        /// own in a Harness: `advance` the clock to when something is due, then call this.
        pub fn runSchedules(h: *Self) !usize {
            const app = h.hostApp();
            return app.runSchedules(h.arena_state.child_allocator, &h.schedule);
        }

        /// The job document a 202 `job_started` reply points to (`GET /_agent/jobs/{id}`):
        /// `status`, and once it is `succeeded` or `failed`, `response`, the envelope the
        /// call would have returned.
        pub fn job(h: *Self, started: Reply) !Reply {
            const url = (started.envelope.get("job") orelse return error.NoJob).string;
            return (try h.operatorDoc(try h.hostApp().job(h.arena(), url["/_agent/jobs/".len..]))) orelse error.NoJob;
        }

        fn operatorDoc(h: *Self, doc: ?[]const u8) !?Reply {
            const body = doc orelse return null;
            const v = try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), body, .{});
            return .{ .status = 200, .body = body, .envelope = v.object, .replayed = false };
        }

        /// `GET path` (discovery documents and traces).
        pub fn get(h: *Self, path: []const u8) !Reply {
            return h.envelopeRequest(.GET, path, "", "", null);
        }

        fn send(h: *Self, path: []const u8, query: []const u8, body: []const u8, key: ?[]const u8) !Reply {
            return h.envelopeRequest(.POST, path, query, body, key);
        }

        fn envelopeRequest(h: *Self, method: @FieldType(host.Request, "method"), path: []const u8, query: []const u8, body: []const u8, key: ?[]const u8) !Reply {
            return h.envelopeRequestAs(method, path, query, body, key, null);
        }

        fn envelopeRequestAs(h: *Self, method: @FieldType(host.Request, "method"), path: []const u8, query: []const u8, body: []const u8, key: ?[]const u8, token: ?[]const u8) !Reply {
            const app = h.hostApp();
            const res = app.handle(h.arena(), .{ .method = method, .path = path, .query = query, .body = body, .idempotency_key = key, .caller = h.caller, .headers = try PairHeaders.make(h.arena(), token, &.{}) });
            const v = try std.json.parseFromSliceLeaky(std.json.Value, h.arena(), res.body, .{});
            return .{ .status = res.status, .body = res.body, .envelope = v.object, .replayed = res.replayed };
        }
    };
}
