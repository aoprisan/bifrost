//! Records of the quotes app. Quotes, the source's state and the sink's counter are
//! memory records (`durability = .memory`): rewritten all the time, never on disk,
//! empty after a restart until the source speaks again.

const std = @import("std");
const bf = @import("bifrost");

/// One ticker's latest quote, as septar serves it: unset fields are `null`.
pub const Quote = struct {
    pub const table = "quote";
    pub const durability = .memory;
    symbol: []const u8,
    bid: ?f64 = null,
    ask: ?f64 = null,
    last: ?f64 = null,
    volume: ?i64 = null,
    /// When the source last sent it (RFC 3339), null before the first tick.
    updated_at: ?[]const u8 = null,
    /// True while the source is disconnected (or before its first tick).
    stale: bool = true,
};

/// A configured ticker (written by the source task as it starts).
pub const Ticker = struct {
    pub const table = "ticker";
    pub const durability = .memory;
    symbol: []const u8,
};

/// The source's connection, record id `source`.
pub const Source = struct {
    pub const table = "source";
    pub const durability = .memory;
    connected: bool = false,
    /// When it last connected or disconnected (RFC 3339).
    since: ?[]const u8 = null,
};

/// What the sink (the fake MQTT broker) received, record id `sink`.
pub const SinkStats = struct {
    pub const table = "sink";
    pub const durability = .memory;
    published: u64 = 0,
    last_topic: ?[]const u8 = null,
};

/// The id a symbol's records are kept under: upper case, as configured.
pub fn key(arena: std.mem.Allocator, symbol: []const u8) ![]const u8 {
    return std.ascii.allocUpperString(arena, std.mem.trim(u8, symbol, " "));
}

/// The topic a symbol's quotes are published on.
pub fn topic(arena: std.mem.Allocator, symbol: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "quote:{s}", .{symbol});
}

/// `ns` (Unix) as RFC 3339 with milliseconds.
pub fn rfc3339(arena: std.mem.Allocator, ns: i64) ![]const u8 {
    const ms = @divFloor(ns, std.time.ns_per_ms);
    const secs: u64 = @intCast(@divFloor(ms, 1000));
    const es: std.time.epoch.EpochSeconds = .{ .secs = secs };
    const day = es.getEpochDay().calculateYearDay();
    const md = day.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>3}Z", .{
        day.year,                           md.month.numeric(),      md.day_index + 1,
        ds.getHoursIntoDay(),               ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
        @as(u64, @intCast(@mod(ms, 1000))),
    });
}

/// A message on the live stream (`/api/v1/ws`).
pub const Message = struct {
    pub fn status(connected: bool) struct { type: []const u8 = "status", source: []const u8 } {
        return .{ .source = if (connected) "connected" else "disconnected" };
    }
    pub fn quote(q: Quote) struct { type: []const u8 = "quote", quote: Quote } {
        return .{ .quote = q };
    }
};

test "rfc3339" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    try std.testing.expectEqualStrings("2026-12-16T10:00:00.250Z", try rfc3339(a.allocator(), 1_797_415_200_250 * std.time.ns_per_ms));
}
