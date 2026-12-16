//! What a tick means: shared by the source task and the tests (which write through
//! `Harness.feed()` exactly as the task does).

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

/// One line from the source: `{"symbol":"AAPL","bid":1.5,"ask":1.6,"last":1.55,"volume":10}`.
pub const Tick = struct {
    symbol: []const u8,
    bid: ?f64 = null,
    ask: ?f64 = null,
    last: ?f64 = null,
    volume: ?i64 = null,
};

/// The configured tickers, each with a quote (stale, empty) unless one exists, and the
/// source disconnected. Run as the source task starts.
pub fn seed(feed: bf.Feed, arena: std.mem.Allocator, tickers: []const []const u8) !void {
    {
        // A batch holds the store lock until deinit: no reads inside its scope.
        var b = try feed.batch();
        defer b.deinit();
        for (tickers) |t| {
            const sym = try m.key(arena, t);
            try b.put(m.Ticker, sym, .{ .symbol = sym });
        }
        try b.commit();
    }
    for (tickers) |t| {
        const sym = try m.key(arena, t);
        if (try feed.read(m.Quote, arena, sym) == null) try feed.put(m.Quote, sym, .{ .symbol = sym });
    }
}

/// Apply one tick: the quote goes fresh, and to the symbol's subscribers. A symbol
/// that is not configured is ignored. `now_ns` stamps `updated_at`.
pub fn apply(feed: bf.Feed, arena: std.mem.Allocator, line: []const u8, now_ns: i64) !void {
    const tick = std.json.parseFromSliceLeaky(Tick, arena, line, .{ .ignore_unknown_fields = true }) catch return error.BadTick;
    const sym = try m.key(arena, tick.symbol);
    if (try feed.read(m.Ticker, arena, sym) == null) return;
    const q: m.Quote = .{
        .symbol = sym,
        .bid = tick.bid,
        .ask = tick.ask,
        .last = tick.last,
        .volume = tick.volume,
        .updated_at = try m.rfc3339(arena, now_ns),
        .stale = false,
    };
    var b = try feed.batch();
    defer b.deinit();
    try b.put(m.Quote, sym, q);
    try b.publish(try m.topic(arena, sym), sym, m.Message.quote(q));
    try b.commit();
}

/// The source connected or went away: record it, tell every client (`status`), and on
/// a disconnect mark every quote stale (and send each to its subscribers).
pub fn connected(feed: bf.Feed, arena: std.mem.Allocator, up: bool, now_ns: i64) !void {
    const quotes = if (up) &[_]m.Quote{} else try feed.list(m.Quote, arena, 10_000);
    var b = try feed.batch();
    defer b.deinit();
    try b.put(m.Source, "source", .{ .connected = up, .since = try m.rfc3339(arena, now_ns) });
    for (quotes) |q| if (!q.stale) {
        var s = q;
        s.stale = true;
        try b.put(m.Quote, q.symbol, s);
        try b.publish(try m.topic(arena, q.symbol), q.symbol, m.Message.quote(s));
    };
    try b.publish(null, null, m.Message.status(up));
    try b.commit();
}
