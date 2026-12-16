//! The sink task: every `sink.interval_ms`, publishes each fresh quote to the broker
//! under `{topic}/{symbol}`, as septar does to MQTT. The broker here is a fake that
//! counts what it receives (`SinkStats`, shown by `/health`); a real one would be an
//! MQTT client on `t.io()`.

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");
const Config = @import("../config.zig").Config;

pub fn run(t: *bf.Task) !void {
    const cfg = t.data(Config);
    while (true) {
        try t.sleep(.fromMilliseconds(cfg.sink.interval_ms));
        try flush(t.feed, t.arena(), cfg.sink.topic);
        t.turn();
    }
}

/// Publish every fresh quote once (the fake broker counts them).
pub fn flush(feed: bf.Feed, arena: std.mem.Allocator, topic: []const u8) !void {
    var stats = (try feed.read(m.SinkStats, arena, "sink")) orelse m.SinkStats{};
    for (try feed.list(m.Quote, arena, 10_000)) |q| {
        if (q.stale) continue;
        stats.published += 1;
        stats.last_topic = try std.fmt.allocPrint(arena, "{s}/{s}", .{ topic, q.symbol });
    }
    try feed.put(m.SinkStats, "sink", stats);
}
