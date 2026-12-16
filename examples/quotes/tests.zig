//! The quotes app on the Harness: ticks written through `h.feed()` as the source task
//! writes them, read over REST and streamed to live connections.

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const m = @import("model.zig");
const Config = @import("config.zig").Config;
const ticks = @import("feeds/ticks.zig");
const sink = @import("feeds/sink.zig");
const main = @import("main.zig");

const H = bf.testing.Harness(ops.all);
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const ms = std.time.ns_per_ms;

const cfg: Config = .{};

fn harness() !H {
    var h = try H.init(std.testing.allocator);
    h.live = main.liveOptions(&cfg);
    h.trace_mode = .writes;
    h.not_found = .rest;
    try ticks.seed(h.feed(), h.arena(), cfg.tickers);
    return h;
}

/// A JSON number as f64 (500.0 is written `500`).
fn num(v: std.json.Value) f64 {
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => std.math.nan(f64),
    };
}

fn typeOf(v: std.json.Value) []const u8 {
    return v.object.get("type").?.string;
}

test "REST: tickers, quotes (stale until a tick), one quote, unknown symbol, unbound path" {
    var h = try harness();
    defer h.deinit();
    const tk = try h.request(.GET, "/api/v1/tickers", .{});
    try expectEqualStrings("[\"AAPL\",\"QQQ\",\"SPY\"]", tk.body);

    const before = try h.request(.GET, "/api/v1/quotes/aapl", .{});
    try expectEqual(@as(u16, 200), before.status);
    try expectEqualStrings("{\"symbol\":\"AAPL\",\"bid\":null,\"ask\":null,\"last\":null,\"volume\":null,\"updated_at\":null,\"stale\":true}", before.body);

    try ticks.connected(h.feed(), h.arena(), true, 0);
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"aapl\",\"bid\":1.5,\"ask\":1.6,\"last\":1.55,\"volume\":10}", 1_797_415_200_250 * ms);
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"MSFT\",\"last\":9}", 0); // not configured: ignored
    const q = try h.request(.GET, "/api/v1/quotes/AAPL", .{});
    try expectEqualStrings("{\"symbol\":\"AAPL\",\"bid\":1.5,\"ask\":1.6,\"last\":1.55,\"volume\":10,\"updated_at\":\"2026-12-16T10:00:00.250Z\",\"stale\":false}", q.body);

    const all = (try (try h.request(.GET, "/api/v1/quotes", .{})).json()).?.array.items;
    try expectEqual(@as(usize, 3), all.len);
    try expectEqualStrings("AAPL", all[0].object.get("symbol").?.string);

    const unknown = try h.request(.GET, "/api/v1/quotes/MSFT", .{});
    try expectEqual(@as(u16, 404), unknown.status);
    try expectEqualStrings("unknown symbol: MSFT", (try unknown.json()).?.object.get("error").?.string);

    const lost = try h.request(.GET, "/api/v1/nope", .{});
    try expectEqual(@as(u16, 404), lost.status);
    try expect((try lost.json()).?.object.get("error").? == .string);

    const health = (try (try h.request(.GET, "/health", .{})).json()).?.object;
    try expectEqualStrings("connected", health.get("source").?.string);
    try expectEqual(@as(i64, 3), health.get("tickers").?.integer);
}

test "a disconnect marks every quote stale and tells clients" {
    var h = try harness();
    defer h.deinit();
    try ticks.connected(h.feed(), h.arena(), true, 0);
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"SPY\",\"last\":500}", 0);
    const c = try h.connect("symbols=SPY");
    _ = try c.messages();
    try ticks.connected(h.feed(), h.arena(), false, 0);
    const got = try c.messages();
    try expectEqual(@as(usize, 2), got.len);
    try expectEqualStrings("quote", typeOf(got[0]));
    try expect(got[0].object.get("quote").?.object.get("stale").?.bool);
    try expectEqualStrings("status", typeOf(got[1]));
    try expectEqualStrings("disconnected", got[1].object.get("source").?.string);
    const q = (try (try h.request(.GET, "/api/v1/quotes/SPY", .{})).json()).?.object;
    try expect(q.get("stale").?.bool);
    try expectEqual(@as(f64, 500), num(q.get("last").?));
}

test "stream: status on connect, subscribe by query and command, snapshot, only subscribed quotes" {
    var h = try harness();
    defer h.deinit();
    try ticks.connected(h.feed(), h.arena(), true, 0);
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"AAPL\",\"last\":200}", 0);

    const a = try h.connect("symbols=aapl");
    const opened = try a.messages();
    try expectEqual(@as(usize, 3), opened.len);
    try expectEqualStrings("connected", opened[0].object.get("source").?.string);
    try expectEqualStrings("subscriptions", typeOf(opened[1]));
    try expectEqualStrings("AAPL", opened[1].object.get("symbols").?.array.items[0].string);
    try expectEqualStrings("snapshot", typeOf(opened[2]));
    try expectEqual(@as(f64, 200), num(opened[2].object.get("quotes").?.array.items[0].object.get("last").?));

    const b = try h.connect("");
    try expectEqual(@as(usize, 1), (try b.messages()).len);
    b.send("{\"op\":\"subscribe\",\"symbols\":[\"QQQ\"]}");
    const sub = try b.messages();
    try expectEqualStrings("subscriptions", typeOf(sub[0]));
    try expectEqualStrings("snapshot", typeOf(sub[1]));

    h.advance(1000 * ms);
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"QQQ\",\"last\":400}", 0);
    try expectEqual(@as(usize, 0), (try a.messages()).len);
    const qq = try b.messages();
    try expectEqual(@as(usize, 1), qq.len);
    try expectEqualStrings("QQQ", qq[0].object.get("quote").?.object.get("symbol").?.string);

    b.send("{\"op\":\"unsubscribe\",\"symbols\":[\"QQQ\"]}");
    try expectEqual(@as(usize, 0), (try b.messages())[0].object.get("symbols").?.array.items.len);
    h.advance(1000 * ms);
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"QQQ\",\"last\":401}", 0);
    try expectEqual(@as(usize, 0), (try b.messages()).len);

    b.send("{\"op\":\"subscribe\",\"symbols\":[\"MSFT\"]}");
    const bad = try b.messages();
    try expectEqualStrings("error", typeOf(bad[0]));
    try expectEqualStrings("unknown symbol: MSFT", bad[0].object.get("error").?.string);
    b.send("{\"op\":\"dance\"}");
    try expectEqualStrings("invalid_command", (try b.messages())[0].object.get("code").?.string);
}

test "stream: per-ticker throttling sends the newest quote of a burst" {
    var h = try harness();
    defer h.deinit();
    const c = try h.connect("symbols=AAPL,SPY");
    _ = try c.messages();
    for (0..5) |i| {
        const line = try std.fmt.allocPrint(h.arena(), "{{\"symbol\":\"AAPL\",\"last\":{d}}}", .{100 + i});
        try ticks.apply(h.feed(), h.arena(), line, 0);
    }
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"SPY\",\"last\":1}", 0);
    const burst = try c.messages();
    try expectEqual(@as(usize, 2), burst.len); // the first AAPL and the first SPY
    try expectEqual(@as(f64, 100), num(burst[0].object.get("quote").?.object.get("last").?));
    h.advance(cfg.live.throttle_ms * ms);
    c.flush();
    const later = try c.messages();
    try expectEqual(@as(usize, 1), later.len);
    try expectEqual(@as(f64, 104), num(later[0].object.get("quote").?.object.get("last").?));
}

test "sink: counts the fresh quotes it publishes" {
    var h = try harness();
    defer h.deinit();
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"AAPL\",\"last\":1}", 0);
    try ticks.apply(h.feed(), h.arena(), "{\"symbol\":\"SPY\",\"last\":1}", 0);
    try sink.flush(h.feed(), h.arena(), cfg.sink.topic);
    const s = (try h.feed().read(m.SinkStats, h.arena(), "sink")).?;
    try expectEqual(@as(u64, 2), s.published);
    try expectEqualStrings("septar/quotes/SPY", s.last_topic.?);
}

test "quiet reads: no traces kept for reads" {
    var h = try harness();
    defer h.deinit();
    const r = try h.request(.GET, "/api/v1/tickers", .{});
    const id = r.header("X-Trace-Id").?;
    const path = try std.fmt.allocPrint(h.arena(), "/_agent/trace/{s}", .{id});
    const t = try h.request(.GET, path, .{});
    try expectEqual(@as(u16, 404), t.status);
    try expect(std.mem.indexOf(u8, t.body, "trace_not_kept") != null);
}
