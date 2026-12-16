//! A quote relay (examples/quotes, cut down) in a norn world: an app task keeps a TCP
//! connection to a tick source and writes the latest quote as a memory record.
//!
//! Host `tick` sends a tick every 100 ms to whoever connects. Host `srv` runs `bf.run`
//! with the source task, which reads ticks with a staleness timeout: no tick for
//! `stale_ms` marks the quote stale and reconnects with backoff. The scenario cuts
//! `tick` off from `srv` for a while, then heals.
//!
//! Checks: before the cut the quote is fresh; during it, once `stale_ms` has passed,
//! it is stale; after the heal it is fresh again with a later tick; the same seed gives
//! the same trace hash twice.

const std = @import("std");
const Io = std.Io;
const http = std.http;
const bf = @import("bifrost");
const norn = @import("norn");

const hosts: []const []const u8 = &.{ "tick", "srv", "chk0", "chk1", "chk2" };
const tick_ms = 100;
const stale_ms = 1000;

// --- the app ---------------------------------------------------------------------------

const Quote = struct {
    pub const table = "quote";
    pub const durability = .memory;
    seq: u64 = 0,
    stale: bool = true,
};

const Get = struct {
    pub const Op = bf.op(.{
        .name = "quote.get",
        .doc = "The latest quote.",
        .effects = &.{.read},
        .Input = struct {},
        .Output = Quote,
        .Errors = error{},
    });
    pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
        return (try ctx.read(Quote, "q")) orelse Quote{};
    }
};

fn setStale(t: *bf.Task) !void {
    var q = (try t.feed.read(Quote, t.arena(), "q")) orelse Quote{};
    q.stale = true;
    try t.feed.put(Quote, "q", q);
}

fn source(t: *bf.Task) !void {
    const io = t.io();
    const s = try t.connect("tick", 9100, .fromMilliseconds(stale_ms));
    defer s.close(io);
    defer setStale(t) catch {};
    var rbuf: [256]u8 = undefined;
    var reader = s.reader(io, &rbuf);
    while (true) {
        const line = try t.within(.fromMilliseconds(stale_ms), Io.Reader.takeDelimiterInclusive, .{ &reader.interface, '\n' });
        const seq = std.fmt.parseInt(u64, std.mem.trimEnd(u8, line, "\n"), 10) catch continue;
        try t.feed.put(Quote, "q", .{ .seq = seq, .stale = false });
        t.turn();
    }
}

fn serverMain(init: std.process.Init) !void {
    return bf.run(init, .{Get}, .{
        .address = "0.0.0.0",
        .port = 8080,
        .db_path = ":memory:",
        .transport = .std_io,
        .tasks = &.{bf.task("source", source, .{ .restart = .{ .min_ms = 200, .max_ms = 1000 } })},
    });
}

// --- the tick source -------------------------------------------------------------------

fn tickMain(init: std.process.Init) !void {
    const io = init.io;
    const ip = try Io.net.IpAddress.parse("0.0.0.0", 9100);
    var server = try ip.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        const s = try server.accept(io);
        group.concurrent(io, ticks, .{ io, s }) catch s.close(io);
    }
}

fn ticks(io: Io, s: Io.net.Stream) Io.Cancelable!void {
    defer s.close(io);
    var wbuf: [64]u8 = undefined;
    var w = s.writer(io, &wbuf);
    while (true) {
        // The tick is the virtual clock's 100 ms count: later ticks, bigger numbers.
        const now = Io.Clock.awake.now(io).nanoseconds;
        w.interface.print("{d}\n", .{@divFloor(now, tick_ms * std.time.ns_per_ms)}) catch return;
        w.interface.flush() catch return;
        try io.sleep(.fromMilliseconds(tick_ms), .awake);
    }
}

// --- checks ----------------------------------------------------------------------------

const Seen = struct { seq: u64, stale: bool };
var seen: [3]?Seen = .{ null, null, null };

fn checkMain(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const slot = try std.fmt.parseInt(usize, args[1], 10);
    var hc: http.Client = .{ .allocator = init.gpa, .io = io };
    defer hc.deinit();
    while (true) {
        if (ask(&hc)) |q| {
            seen[slot] = q;
            return;
        } else |_| try io.sleep(.fromMilliseconds(100), .awake);
    }
}

fn ask(hc: *http.Client) !Seen {
    const uri = try std.Uri.parse("http://srv:8080/op/quote.get");
    var req = try hc.request(.POST, uri, .{
        .redirect_behavior = .unhandled,
        .headers = .{ .content_type = .{ .override = "application/json" } },
    });
    defer req.deinit();
    errdefer if (req.connection) |c| {
        c.closing = true;
    };
    var body = "{}".*;
    try req.sendBodyComplete(&body);
    var res = try req.receiveHead(&.{});
    var tbuf: [64]u8 = undefined;
    var reply: [512]u8 = undefined;
    const n = try res.reader(&tbuf).readSliceShort(&reply);
    if (res.head.status != .ok) return error.UnexpectedStatus;
    var mem: [2048]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&mem);
    const env = try std.json.parseFromSliceLeaky(struct { data: Seen }, fba.allocator(), reply[0..n], .{ .ignore_unknown_fields = true });
    return env.data;
}

fn checkAt(w: *norn.World, slot: usize) !Seen {
    const ids = [_][]const u8{ "0", "1", "2" };
    try w.spawnMain(hosts[2 + slot], checkMain, .{ .args = &.{ "check", ids[slot] } });
    const Cond = struct {
        var s: usize = 0;
        fn done(_: *norn.World) bool {
            return seen[s] != null;
        }
    };
    Cond.s = slot;
    try w.runUntil(Cond.done, .fromSeconds(30));
    return seen[slot] orelse error.NoAnswer;
}

// --- scenario --------------------------------------------------------------------------

fn scenario(w: *norn.World) !void {
    seen = .{ null, null, null };
    var prng: std.Random.DefaultPrng = .init(w.seed());
    const r = prng.random();
    try w.spawnMain("tick", tickMain, .{});
    try w.spawnMain("srv", serverMain, .{ .args = &.{"quotes"} });
    try w.runFor(.fromMilliseconds(2000));
    const before = try checkAt(w, 0);
    if (before.stale or before.seq == 0) return error.NotFreshBeforeCut;

    try w.partition(&.{"tick"}, &.{"srv"});
    // Past the staleness window (plus a margin for the read in flight).
    try w.runFor(.fromMilliseconds(stale_ms + 500 + r.intRangeLessThan(i64, 0, 3000)));
    const during = try checkAt(w, 1);
    if (!during.stale) return error.NotStaleDuringCut;

    w.heal();
    // The task reconnects within its backoff (at most 1 s), plus a few ticks.
    try w.runFor(.fromMilliseconds(3000));
    const after = try checkAt(w, 2);
    if (after.stale) return error.StaleAfterHeal;
    if (after.seq <= before.seq) return error.NoNewTicks;
}

test "bifrost under norn: a source partition marks quotes stale, a heal freshens them" {
    // The source task logs a warning each time it restarts; the test runner fails on those.
    std.testing.log_level = .err;
    try norn.run(.{
        .gpa = std.testing.allocator,
        .hosts = hosts,
        .seeds = .{ .count = 20 },
        .stack_size = 1 << 20,
        .environ = std.testing.environ,
    }, scenario);
}

test "bifrost under norn: quotes, one seed, one trace" {
    std.testing.log_level = .err;
    for (0..5) |i| {
        const seed = (norn.Seeds{ .first = 0x9407 }).get(@intCast(i));
        var hashes: [2]u64 = undefined;
        for (&hashes) |*h| {
            const w = try norn.World.init(std.testing.allocator, .{ .seed = seed, .hosts = hosts, .stack_size = 1 << 20 });
            defer w.deinit();
            try scenario(w);
            h.* = w.traceHash();
        }
        try std.testing.expectEqual(hashes[0], hashes[1]);
    }
}
