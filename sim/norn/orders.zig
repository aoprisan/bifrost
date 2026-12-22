//! A bifrost app served on the std.Io transport inside a norn world.
//!
//! Host `srv` runs an unchanged `main` that calls `bf.run`: the real HTTP server, its
//! connection tasks and its job worker, with records in an in-memory SQLite database
//! (SQLite does its own I/O, which norn cannot see, so nothing touches a file). Three
//! clients place orders with `std.http.Client`, each with an Idempotency-Key, and retry
//! on resets, timeouts and 5xx while partitions cut them off from the server, under
//! swarm faults in the second test. After `heal`, host `chk` asks the server for its
//! totals.
//!
//! The crash tests kill the server mid-call as well and start it again on the same
//! database: the store lives in the scenario and `Store.afterCrash` leaves it as a killed
//! process would.
//!
//! Checks: every order is acknowledged; every retry of a key is answered with the same
//! order id; the server holds each order exactly once (count and sum); the same seed gives
//! the same trace hash twice.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const bf = @import("bifrost");
const host = @import("bifrost_host");
const norn = @import("norn");

const hosts: []const []const u8 = &.{ "srv", "c1", "c2", "c3", "chk" };
const clients = 3;
const orders = 10;
/// A client abandons an attempt after this long and retries.
const attempt_timeout_ms = 500;

// --- the app ---------------------------------------------------------------------------

const Order = struct {
    pub const id_prefix = "ord";
    id: []const u8 = "",
    client: u32,
    seq: u32,
    amount: i64,
};

const Place = struct {
    pub const Op = bf.op(.{
        .name = "order.place",
        .doc = "Place an order and return its id. Retrying with the same Idempotency-Key returns the same id.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct { client: u32, seq: u32, amount: i64 },
        .Output = struct { order_id: []const u8 },
        .Errors = error{},
    });
    pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
        return .{ .order_id = try ctx.insert(Order, .{ .client = in.client, .seq = in.seq, .amount = in.amount }) };
    }
};

const Totals = struct {
    pub const Op = bf.op(.{
        .name = "order.totals",
        .doc = "Count the orders and add up their amounts.",
        .effects = &.{.read},
        .Input = struct {},
        .Output = struct { orders: u32, amount: i64, duplicates: u32 },
        .Errors = error{},
    });
    pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
        const all = try ctx.list(Order, 1000);
        var seen: [clients][orders]bool = @splat(@splat(false));
        var out: Op.Output = .{ .orders = @intCast(all.len), .amount = 0, .duplicates = 0 };
        for (all) |o| {
            out.amount += o.amount;
            if (seen[o.client][o.seq]) out.duplicates += 1;
            seen[o.client][o.seq] = true;
        }
        return out;
    }
};

fn serverMain(init: std.process.Init) !void {
    return bf.run(init, .{ Place, Totals }, .{
        .address = "0.0.0.0",
        .port = 8080,
        .db_path = ":memory:",
        .transport = .std_io,
    });
}

/// The database of the crash tests, which outlives the server.
var durable: ?*host.Store = null;

/// `serverMain` on `durable`.
fn durableServerMain(init: std.process.Init) !void {
    const table = comptime bf.routes(.{ Place, Totals });
    const app: host.App = .{ .io = init.io, .routes = &table, .store = durable.? };
    return host.serve(init.io, init.gpa, &app, .{ .address = "0.0.0.0", .port = 8080, .transport = .std_io });
}

// --- what the clients saw --------------------------------------------------------------

const Violation = struct { err: anyerror, client: u32, seq: u32 };

const State = struct {
    /// The order id each order was first acknowledged with.
    ids: [clients][orders][32]u8 = undefined,
    id_len: [clients][orders]u8 = @splat(@splat(0)),
    acked: [clients]u32 = @splat(0),
    attempts: u32 = 0,
    timeouts: u32 = 0,
    errors: u32 = 0,
    totals: ?struct { orders: u32, amount: i64, duplicates: u32 } = null,
    violation: ?Violation = null,
};

var state: State = .{};

fn violate(err: anyerror, c: u32, seq: u32) void {
    if (state.violation == null) state.violation = .{ .err = err, .client = c, .seq = seq };
}

fn amountOf(c: u32, seq: u32) i64 {
    return @as(i64, c + 1) * 100 + seq;
}

// --- clients ---------------------------------------------------------------------------

fn clientMain(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const id = try std.fmt.parseInt(u32, args[1], 10);
    var hc: http.Client = .{ .allocator = init.gpa, .io = io };
    defer hc.deinit();
    for (0..orders) |i| {
        const seq: u32 = @intCast(i);
        // Think time, so orders are still flowing when the partitions start.
        var think: [1]u8 = undefined;
        io.random(&think);
        try io.sleep(.fromMilliseconds(50 + @as(i64, think[0])), .awake);
        var key_buf: [32]u8 = undefined;
        const key = try std.fmt.bufPrint(&key_buf, "c{d}-{d}", .{ id, seq });
        var body_buf: [128]u8 = undefined;
        const body = try std.fmt.bufPrint(&body_buf, "{{\"client\":{d},\"seq\":{d},\"amount\":{d}}}", .{ id, seq, amountOf(id, seq) });
        var backoff: i64 = 50;
        while (true) {
            state.attempts += 1;
            var reply: [512]u8 = undefined;
            switch (try attempt(io, &hc, "/op/order.place", key, body, &reply)) {
                .ok => |text| {
                    try acknowledge(id, seq, text);
                    break;
                },
                .timeout => state.timeouts += 1,
                .failed => state.errors += 1,
            }
            try io.sleep(.fromMilliseconds(backoff), .awake);
            backoff = @min(backoff * 2, 2000);
        }
    }
}

/// Record the order id an acknowledgement carries; a retry must get the first one.
fn acknowledge(c: u32, seq: u32, text: []const u8) !void {
    var mem: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&mem);
    const env = std.json.parseFromSliceLeaky(struct { ok: bool, data: struct { order_id: []const u8 } }, fba.allocator(), text, .{ .ignore_unknown_fields = true }) catch
        return violate(error.BadReply, c, seq);
    const got = env.data.order_id;
    if (got.len > 32) return violate(error.BadReply, c, seq);
    if (state.id_len[c][seq] == 0) {
        @memcpy(state.ids[c][seq][0..got.len], got);
        state.id_len[c][seq] = @intCast(got.len);
        state.acked[c] += 1;
    } else if (!std.mem.eql(u8, state.ids[c][seq][0..state.id_len[c][seq]], got)) {
        violate(error.DifferentOrderId, c, seq);
    }
}

fn checkMain(init: std.process.Init) !void {
    const io = init.io;
    var hc: http.Client = .{ .allocator = init.gpa, .io = io };
    defer hc.deinit();
    while (true) {
        var reply: [512]u8 = undefined;
        switch (try attempt(io, &hc, "/op/order.totals", null, "{}", &reply)) {
            .ok => |text| {
                var mem: [2048]u8 = undefined;
                var fba: std.heap.FixedBufferAllocator = .init(&mem);
                const T = @FieldType(State, "totals");
                const env = try std.json.parseFromSliceLeaky(struct { data: @typeInfo(T).optional.child }, fba.allocator(), text, .{ .ignore_unknown_fields = true });
                state.totals = env.data;
                return;
            },
            .timeout, .failed => try io.sleep(.fromMilliseconds(200), .awake),
        }
    }
}

const Outcome = union(enum) { ok: []const u8, timeout, failed };

/// One request, abandoned (canceled) if it takes longer than `attempt_timeout_ms`.
fn attempt(io: Io, hc: *http.Client, path: []const u8, key: ?[]const u8, body: []const u8, reply: []u8) Io.Cancelable!Outcome {
    const U = union(enum) { reply: anyerror!Outcome, timeout: Io.Cancelable!void };
    var buf: [2]U = undefined;
    var sel: Io.Select(U) = .init(io, &buf);
    sel.concurrent(.reply, post, .{ hc, path, key, body, reply }) catch return .failed;
    sel.concurrent(.timeout, Io.sleep, .{ io, .fromMilliseconds(attempt_timeout_ms), .awake }) catch {
        sel.cancelDiscard();
        return .failed;
    };
    const first = sel.await() catch |err| {
        sel.cancelDiscard();
        return err;
    };
    sel.cancelDiscard();
    return switch (first) {
        .reply => |r| r catch |err| switch (err) {
            error.Canceled => error.Canceled,
            else => .failed,
        },
        .timeout => .timeout,
    };
}

/// One POST through `std.http.Client`'s request API (not `fetch`, and never reusing a
/// connection after an error: two std 0.17.1 client bugs norn found, see norn's
/// `src/sim/http.zig`). 200 is `.ok`; any other status is a failure to retry.
fn post(hc: *http.Client, path: []const u8, key: ?[]const u8, body: []const u8, reply: []u8) anyerror!Outcome {
    var url_buf: [64]u8 = undefined;
    const uri = try std.Uri.parse(try std.fmt.bufPrint(&url_buf, "http://srv:8080{s}", .{path}));
    const extra: []const http.Header = if (key) |k| &.{.{ .name = "Idempotency-Key", .value = k }} else &.{};
    var req = try hc.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .content_type = .{ .override = "application/json" } },
        .extra_headers = extra,
    });
    defer req.deinit();
    errdefer if (req.connection) |c| {
        c.closing = true;
    };
    var send_buf: [128]u8 = undefined;
    @memcpy(send_buf[0..body.len], body);
    try req.sendBodyComplete(send_buf[0..body.len]);
    var res = try req.receiveHead(&.{});
    var tbuf: [64]u8 = undefined;
    const r = res.reader(&tbuf);
    const n = try r.readSliceShort(reply);
    if (res.head.status != .ok) return error.UnexpectedStatus;
    return .{ .ok = reply[0..n] };
}

// --- scenario --------------------------------------------------------------------------

fn scenario(w: *norn.World) !void {
    return play(w, false);
}

fn crashScenario(w: *norn.World) !void {
    var store = try host.Store.open(":memory:");
    defer store.close();
    durable = &store;
    defer durable = null;
    return play(w, true);
}

fn play(w: *norn.World, crashes: bool) !void {
    state = .{};
    var prng: std.Random.DefaultPrng = .init(w.seed());
    const r = prng.random();
    if (crashes)
        try w.spawnMain("srv", durableServerMain, .{})
    else
        try w.spawnMain("srv", serverMain, .{ .args = &.{"orders"} });
    for (0..clients) |i| {
        const id = [_][]const u8{ "0", "1", "2" };
        try w.spawnMain(hosts[1 + i], clientMain, .{ .args = &.{ "client", id[i] } });
    }
    // Two cuts between a client and the server while orders flow, from the seed.
    var t: u64 = 0;
    var heal_at: u64 = 0;
    for (0..2) |_| {
        const at = t + r.intRangeLessThan(u64, 50, 1500);
        const len = r.intRangeLessThan(u64, 200, 6000);
        try w.runFor(.fromMilliseconds(@intCast(at - t)));
        t = at;
        if (state.violation) |v| return v.err;
        try w.partition(&.{hosts[1 + r.uintLessThan(usize, clients)]}, &.{"srv"});
        heal_at = @max(heal_at, at + len);
    }
    if (crashes) for (0..2) |i| {
        try w.runFor(.fromMilliseconds(r.intRangeLessThan(i64, 20, 700)));
        // The first kill comes at any moment, the second right after a commit whose
        // answer has not arrived. The commit and the answer leave in one step, so the
        // clients are cut off too, or the answer in flight would still reach them.
        if (i == 1) w.runUntil(committedUnheard, .fromSeconds(5)) catch |err| switch (err) {
            error.Timeout, error.Deadlock => {},
            else => return err,
        };
        if (i == 1) try w.partition(hosts[1 .. 1 + clients], &.{"srv"});
        try w.crash("srv");
        try durable.?.afterCrash();
        const down = r.intRangeLessThan(i64, 0, 400);
        try w.runFor(.fromMilliseconds(down));
        try w.restartMain("srv", durableServerMain, .{});
        if (i == 1) try w.unpartition(hosts[1 .. 1 + clients], &.{"srv"});
    };
    t = @intCast(@divTrunc(w.now().nanoseconds, std.time.ns_per_ms));
    try w.runFor(.fromMilliseconds(@intCast(heal_at -| t)));
    if (state.violation) |v| return v.err;
    w.heal();
    try w.runUntil(clientsDone, .fromSeconds(120));
    if (state.violation) |v| return v.err;
    for (0..clients) |c| {
        if (w.exitCode(hosts[1 + c]) != 0) return error.ClientFailed;
        if (state.acked[c] != orders) return error.OrderNotAcknowledged;
    }
    try w.spawnMain("chk", checkMain, .{});
    try w.runUntil(checked, .fromSeconds(30));
    const totals = state.totals orelse return error.NoTotals;
    var expected: i64 = 0;
    for (0..clients) |c| for (0..orders) |s| {
        expected += amountOf(@intCast(c), @intCast(s));
    };
    if (totals.duplicates != 0) return error.OrderAppliedTwice;
    if (totals.orders != clients * orders) return error.WrongOrderCount;
    if (totals.amount != expected) return error.WrongAmount;
}

/// The store holds an order no client has been told about.
fn committedUnheard() bool {
    var heard: usize = 0;
    for (state.acked) |n| heard += n;
    const stored = durable.?.recordCount() catch return false;
    return stored > heard;
}

fn clientsDone(w: *norn.World) bool {
    if (state.violation != null) return true;
    for (hosts[1 .. 1 + clients]) |h| if (w.exitCode(h) == null) return false;
    return true;
}

fn checked(w: *norn.World) bool {
    return w.exitCode("chk") != null;
}

test "bifrost under norn: idempotent orders through partitions" {
    try norn.run(.{
        .gpa = std.testing.allocator,
        .hosts = hosts,
        .seeds = .{ .count = 40 },
        .stack_size = 1 << 20,
        .environ = std.testing.environ,
    }, scenario);
}

test "bifrost under norn: idempotent orders under swarm faults" {
    try norn.run(.{
        .gpa = std.testing.allocator,
        .hosts = hosts,
        .seeds = .{ .count = 40, .first = 0x5eed },
        .faults = .swarm,
        .stack_size = 1 << 20,
        .environ = std.testing.environ,
    }, scenario);
}

test "bifrost under norn: a killed server loses no order and repeats none" {
    try norn.run(.{
        .gpa = std.testing.allocator,
        .hosts = hosts,
        .seeds = .{ .count = 60, .first = 0xdead },
        .faults = .swarm,
        .stack_size = 1 << 20,
        .environ = std.testing.environ,
    }, crashScenario);
}

test "bifrost under norn: one seed, one trace" {
    for (0..10) |i| {
        const seed = (norn.Seeds{ .first = 0xb1f0 }).get(@intCast(i));
        var hashes: [2]u64 = undefined;
        for (&hashes) |*h| {
            const w = try norn.World.init(std.testing.allocator, .{ .seed = seed, .hosts = hosts, .faults = .swarm, .stack_size = 1 << 20 });
            defer w.deinit();
            try if (i % 2 == 0) scenario(w) else crashScenario(w);
            h.* = w.traceHash();
        }
        try std.testing.expectEqual(hashes[0], hashes[1]);
    }
}
