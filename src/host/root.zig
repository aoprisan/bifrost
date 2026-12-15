//! bifrost_host: the shared host core used by bifrost (Zig) and galdr (Roc).
//!
//! Owns transport, the SQLite store, idempotency records, commit tokens and traces.
//! It knows nothing about how operations are declared; it routes `POST /op/{name}` to a
//! table of `Route`s built by the caller and wraps every answer in the contract envelope
//! (docs/agent-contract.md section 3). Must not import `bifrost`.

const std = @import("std");

/// The HTTP transport. Any replacement (e.g. fourneau) must offer the same
/// `serve(io, gpa, app, options) !void` that turns each HTTP request into a
/// `Request`, calls `App.handle` and writes the returned `Response` unchanged.
pub const Transport = @import("http.zig");

/// The SQLite binding behind `Store`.
pub const sqlite = @import("sqlite.zig");

pub const EffectKind = enum { insert, update, delete, external, money, irreversible };

/// One effect, as shown to a caller in a plan and stored in a trace.
pub const Effect = struct {
    kind: EffectKind,
    target: []const u8,
    summary: []const u8,
};

/// Mode a request runs in. In `.plan`, writes and external calls are recorded, not applied.
pub const Mode = enum { live, plan };

pub const ServeOptions = struct {
    /// IPv4 or IPv6 literal to bind.
    address: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    db_path: []const u8 = "app.sqlite",
    /// Set by the conformance suite; never in production.
    auto_approve: bool = false,
};

/// Placeholder for the SQLite-backed store (milestone M3).
pub const Store = struct {
    // TODO(M3): connection, prepared statements, idempotency and trace tables.
};

/// A transport-neutral HTTP request. Slices are owned by the transport and live for
/// the request.
pub const Request = struct {
    method: Method,
    /// Path without the query string, e.g. `/op/invoice.create`.
    path: []const u8,
    /// Raw query string without `?`, e.g. `mode=plan`.
    query: []const u8 = "",
    body: []const u8 = "",
    idempotency_key: ?[]const u8 = null,

    pub const Method = enum { GET, POST, other };
};

/// A transport-neutral HTTP response; `body` is JSON allocated from the request arena.
pub const Response = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8 = "application/json",
};

/// One help hint in a problem: an operation that can fix the error, and why.
pub const Next = struct { op: []const u8, why: []const u8 };

/// A failure, rendered as the envelope's `error` member (RFC 9457 plus extensions).
pub const Problem = struct {
    status: u16,
    /// snake_case code, e.g. `customer_not_found` or `invalid_input`.
    code: []const u8,
    /// URN naming the error, e.g. `urn:op:invoice.create:customer_not_found`.
    type: []const u8,
    title: []const u8,
    detail: ?[]const u8 = null,
    /// JSON Pointer of the offending input field, when known.
    path: ?[]const u8 = null,
    retryable: bool = false,
    next: []const Next = &.{},

    /// A contract-level (not operation-specific) problem.
    pub fn framework(status: u16, comptime code: []const u8, title: []const u8) Problem {
        return .{ .status = status, .code = code, .type = "urn:agent-contract:" ++ code, .title = title };
    }
};

/// What one operation call produced.
pub const Outcome = union(enum) {
    /// `data` is the operation's output, already serialised as JSON.
    ok: struct { data: []const u8, effects: []const Effect = &.{} },
    err: Problem,
};

/// Everything an operation adapter receives for one call.
pub const Call = struct {
    arena: std.mem.Allocator,
    mode: Mode,
    /// Raw request body; the adapter decodes it against the operation's input schema.
    body: []const u8,
    idempotency_key: ?[]const u8,
    store: *Store,
};

/// One routable operation. `call` must not fail: every error becomes a `Problem`.
pub const Route = struct {
    name: []const u8,
    call: *const fn (*const Call) Outcome,
    /// Calls without a non-empty `Idempotency-Key` header get 428 before `call` runs.
    idempotency_key_required: bool = false,
};

/// The host application: a route table plus the services handlers reach through `Ctx`.
pub const App = struct {
    io: std.Io,
    routes: []const Route,
    store: *Store,

    /// Answer one request. Never fails: allocation failure while building the answer
    /// yields a static 500 envelope.
    pub fn handle(app: *const App, arena: std.mem.Allocator, req: Request) Response {
        var trace_buf: [trace_len]u8 = undefined;
        const trace = app.newTraceId(&trace_buf);
        return app.route(arena, req, trace) catch Response{ .status = 500, .body = oom_body };
    }

    fn route(app: *const App, arena: std.mem.Allocator, req: Request, trace: []const u8) !Response {
        const prefix = "/op/";
        if (!std.mem.startsWith(u8, req.path, prefix)) {
            return problemResponse(arena, trace, Problem.framework(404, "not_found", "No such endpoint"));
        }
        const rest = req.path[prefix.len..];
        if (std.mem.endsWith(u8, rest, "/commit")) {
            // TODO(M3): apply a plan from its commit token.
            return problemResponse(arena, trace, Problem.framework(501, "not_implemented", "Commit is not implemented yet"));
        }
        if (req.method != .POST) {
            var p = Problem.framework(405, "method_not_allowed", "Operations are called with POST");
            p.detail = "POST /op/{name} with the input as a JSON body";
            return problemResponse(arena, trace, p);
        }

        const r = app.find(rest) orelse {
            var p = Problem.framework(404, "unknown_op", "Unknown operation");
            p.detail = try std.fmt.allocPrint(arena, "no operation named \"{s}\"", .{rest});
            p.next = try app.closeNames(arena, rest);
            return problemResponse(arena, trace, p);
        };

        const mode = parseMode(req.query) orelse {
            var p = Problem.framework(400, "invalid_input", "mode must be live or plan");
            p.path = "?mode";
            return problemResponse(arena, trace, p);
        };

        if (r.idempotency_key_required and (req.idempotency_key == null or req.idempotency_key.?.len == 0)) {
            var p = Problem.framework(428, "idempotency_key_required", "Idempotency-Key header required");
            p.detail = try std.fmt.allocPrint(arena, "\"{s}\" has side effects; send a unique Idempotency-Key header and reuse it on retries", .{r.name});
            return problemResponse(arena, trace, p);
        }

        const call: Call = .{
            .arena = arena,
            .mode = mode,
            .body = req.body,
            .idempotency_key = req.idempotency_key,
            .store = app.store,
        };
        return switch (r.call(&call)) {
            .ok => |ok| .{ .status = 200, .body = try okEnvelope(arena, trace, ok.data) },
            .err => |p| problemResponse(arena, trace, p),
        };
    }

    fn find(app: *const App, name: []const u8) ?Route {
        for (app.routes) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    /// Up to three operation names that are probably what the caller meant.
    fn closeNames(app: *const App, arena: std.mem.Allocator, name: []const u8) ![]const Next {
        var out: std.ArrayList(Next) = .empty;
        const resource = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
        for (app.routes) |r| {
            if (out.items.len == 3) break;
            const same_resource = resource.len > 0 and std.mem.startsWith(u8, r.name, resource) and
                r.name.len > resource.len and r.name[resource.len] == '.';
            if (same_resource or editDistanceAtMost(name, r.name, 3)) {
                try out.append(arena, .{ .op = r.name, .why = "closest existing operation" });
            }
        }
        return out.items;
    }

    const trace_len = 3 + 16;

    fn newTraceId(app: *const App, buf: *[trace_len]u8) []const u8 {
        var bytes: [8]u8 = undefined;
        app.io.random(&bytes);
        buf[0..3].* = "tr_".*;
        _ = std.fmt.bufPrint(buf[3..], "{x}", .{&bytes}) catch unreachable;
        return buf;
    }
};

const oom_body =
    \\{"ok":false,"trace":"tr_unavailable","error":{"type":"urn:agent-contract:internal","code":"internal","title":"Out of memory","retryable":true,"next":[]}}
;

fn parseMode(query: []const u8) ?Mode {
    var it = std.mem.splitScalar(u8, query, '&');
    var mode: Mode = .live;
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], "mode")) continue;
        mode = std.meta.stringToEnum(Mode, pair[eq + 1 ..]) orelse return null;
    }
    return mode;
}

fn okEnvelope(arena: std.mem.Allocator, trace: []const u8, data: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"ok\":true,\"data\":");
    try w.writeAll(data);
    try w.writeAll(",\"trace\":");
    try std.json.Stringify.value(trace, .{}, w);
    try w.writeAll(",\"truncated\":false}");
    return aw.written();
}

fn problemResponse(arena: std.mem.Allocator, trace: []const u8, p: Problem) !Response {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"ok\":false,\"trace\":");
    try std.json.Stringify.value(trace, .{}, w);
    try w.writeAll(",\"error\":");
    try std.json.Stringify.value(.{
        .type = p.type,
        .code = p.code,
        .title = p.title,
        .detail = p.detail,
        .path = p.path,
        .retryable = p.retryable,
        .next = p.next,
    }, .{ .emit_null_optional_fields = false }, w);
    try w.writeAll("}");
    return .{ .status = p.status, .body = aw.written() };
}

/// Whether the Levenshtein distance between `a` and `b` is at most `max`.
fn editDistanceAtMost(a: []const u8, b: []const u8, comptime max: usize) bool {
    const n = 64;
    if (a.len >= n or b.len >= n) return false;
    if ((if (a.len > b.len) a.len - b.len else b.len - a.len) > max) return false;
    var prev: [n]usize = undefined;
    var cur: [n]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const sub = prev[j] + @intFromBool(ca != cb);
            cur[j + 1] = @min(sub, prev[j + 1] + 1, cur[j] + 1);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len] <= max;
}

/// snake_case code for a Zig error name, used in problem+json `code`.
pub fn errorCode(comptime name: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (name, 0..) |c, i| {
            if (std.ascii.isUpper(c)) {
                if (i > 0) out = out ++ "_";
                out = out ++ [_]u8{std.ascii.toLower(c)};
            } else {
                out = out ++ [_]u8{c};
            }
        }
        return out;
    }
}

/// Human title for a Zig error name: `CustomerNotFound` -> `Customer not found`.
pub fn errorTitle(comptime name: []const u8) []const u8 {
    comptime {
        const code = errorCode(name);
        var out: [code.len]u8 = undefined;
        for (code, 0..) |c, i| out[i] = if (c == '_') ' ' else c;
        out[0] = std.ascii.toUpper(out[0]);
        const final = out;
        return &final;
    }
}

const testing = std.testing;

test "errorCode" {
    try testing.expectEqualStrings("customer_not_found", comptime errorCode("CustomerNotFound"));
    try testing.expectEqualStrings("plan_stale", comptime errorCode("PlanStale"));
}

test "errorTitle" {
    try testing.expectEqualStrings("Customer not found", comptime errorTitle("CustomerNotFound"));
}

test "parseMode" {
    try testing.expectEqual(Mode.live, parseMode("").?);
    try testing.expectEqual(Mode.plan, parseMode("mode=plan").?);
    try testing.expectEqual(Mode.plan, parseMode("fields=a&mode=plan").?);
    try testing.expectEqual(@as(?Mode, null), parseMode("mode=yolo"));
}

test "editDistanceAtMost" {
    try testing.expect(editDistanceAtMost("invoice.creat", "invoice.create", 1));
    try testing.expect(!editDistanceAtMost("customer.search", "invoice.create", 3));
}

const test_routes = struct {
    fn echo(c: *const Call) Outcome {
        const data = std.fmt.allocPrint(c.arena, "{{\"mode\":\"{s}\",\"body\":{s}}}", .{ @tagName(c.mode), c.body }) catch
            return .{ .err = Problem.framework(500, "internal", "oom") };
        return .{ .ok = .{ .data = data } };
    }
    fn fail(_: *const Call) Outcome {
        return .{ .err = .{
            .status = 422,
            .code = "customer_not_found",
            .type = "urn:op:test.fail:customer_not_found",
            .title = "Customer not found",
            .next = &.{.{ .op = "customer.search", .why = "find it" }},
        } };
    }
    const all = [_]Route{
        .{ .name = "test.echo", .call = echo },
        .{ .name = "test.fail", .call = fail },
        .{ .name = "test.write", .call = echo, .idempotency_key_required = true },
    };
};

fn testHandle(arena: std.mem.Allocator, req: Request) !std.json.Value {
    var store: Store = .{};
    const app: App = .{ .io = testing.io, .routes = &test_routes.all, .store = &store };
    const res = app.handle(arena, req);
    var v = try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{});
    try v.object.put(arena, "_status", .{ .integer = res.status });
    return v;
}

test "App.handle wraps success in the envelope" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.echo", .query = "mode=plan", .body = "{\"a\":1}" });
    try testing.expectEqual(@as(i64, 200), v.object.get("_status").?.integer);
    try testing.expect(v.object.get("ok").?.bool);
    try testing.expect(!v.object.get("truncated").?.bool);
    try testing.expect(std.mem.startsWith(u8, v.object.get("trace").?.string, "tr_"));
    const data = v.object.get("data").?.object;
    try testing.expectEqualStrings("plan", data.get("mode").?.string);
    try testing.expectEqual(@as(i64, 1), data.get("body").?.object.get("a").?.integer);
}

test "App.handle renders problems" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.fail" });
    try testing.expectEqual(@as(i64, 422), v.object.get("_status").?.integer);
    try testing.expect(!v.object.get("ok").?.bool);
    const e = v.object.get("error").?.object;
    try testing.expectEqualStrings("customer_not_found", e.get("code").?.string);
    try testing.expectEqualStrings("customer.search", e.get("next").?.array.items[0].object.get("op").?.string);
    try testing.expect(e.get("path") == null);
}

test "App.handle: unknown op suggests close names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.ecno" });
    try testing.expectEqual(@as(i64, 404), v.object.get("_status").?.integer);
    const e = v.object.get("error").?.object;
    try testing.expectEqualStrings("unknown_op", e.get("code").?.string);
    try testing.expect(e.get("next").?.array.items.len >= 1);
}

test "App.handle: 428 without Idempotency-Key on a keyed op" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.write", .body = "{}" });
    try testing.expectEqual(@as(i64, 428), v.object.get("_status").?.integer);
    try testing.expectEqualStrings("idempotency_key_required", v.object.get("error").?.object.get("code").?.string);
    const empty = try testHandle(arena, .{ .method = .POST, .path = "/op/test.write", .body = "{}", .idempotency_key = "" });
    try testing.expectEqual(@as(i64, 428), empty.object.get("_status").?.integer);
    const ok = try testHandle(arena, .{ .method = .POST, .path = "/op/test.write", .body = "{}", .idempotency_key = "k" });
    try testing.expectEqual(@as(i64, 200), ok.object.get("_status").?.integer);
}

test "App.handle: wrong method, bad mode, other paths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(i64, 405), (try testHandle(arena, .{ .method = .GET, .path = "/op/test.echo" })).object.get("_status").?.integer);
    try testing.expectEqual(@as(i64, 400), (try testHandle(arena, .{ .method = .POST, .path = "/op/test.echo", .query = "mode=x" })).object.get("_status").?.integer);
    try testing.expectEqual(@as(i64, 404), (try testHandle(arena, .{ .method = .GET, .path = "/" })).object.get("_status").?.integer);
}

test {
    _ = Transport;
    _ = sqlite;
}
