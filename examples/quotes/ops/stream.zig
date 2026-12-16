//! Shared by the live-stream commands: subscribe a connection to symbols and send it
//! what septar sends then (`subscriptions`, then a `snapshot` of those quotes).

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Error = error{UnknownSymbol} || bf.FrameworkError;

/// Subscribe (or unsubscribe) the connection to each of `symbols`; unknown ones fail.
pub fn change(ctx: *bf.Ctx, symbols: []const []const u8, on: bool) Error!void {
    for (symbols) |s| {
        const sym = try m.key(ctx.arena, s);
        if (sym.len == 0) continue;
        if (try ctx.read(m.Ticker, sym) == null)
            return ctx.fail(error.UnknownSymbol, try std.fmt.allocPrint(ctx.arena, "unknown symbol: {s}", .{sym}));
        const t = try m.topic(ctx.arena, sym);
        if (on) try ctx.subscribe(t) else _ = ctx.unsubscribe(t);
    }
}

/// Reply `{"type":"subscriptions","symbols":[...]}` and, when `snapshot`, the
/// subscribed symbols' quotes.
pub fn report(ctx: *bf.Ctx, snapshot: bool) Error!void {
    const topics = try ctx.topics();
    const syms = try ctx.arena.alloc([]const u8, topics.len);
    for (topics, syms) |t, *s| s.* = t["quote:".len..];
    try ctx.reply(.{ .type = "subscriptions", .symbols = syms });
    if (!snapshot) return;
    var quotes: std.ArrayList(m.Quote) = .empty;
    for (syms) |s| if (try ctx.read(m.Quote, s)) |q| try quotes.append(ctx.arena, q);
    try ctx.reply(.{ .type = "snapshot", .quotes = quotes.items });
}

/// `AAPL, spy` -> `{"AAPL", "SPY"}`.
pub fn split(arena: std.mem.Allocator, list: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, list, ',');
    while (it.next()) |s| try out.append(arena, s);
    return out.items;
}
