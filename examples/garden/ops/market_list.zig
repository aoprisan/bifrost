//! market.list

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "market.list",
    .doc = "Open offers, newest first, optionally of one seed key; no token needed.",
    .effects = &.{.read},
    .Input = struct { seed: ?[]const u8 = null, limit: ?i64 = null },
    .Output = struct { offers: []const m.OfferOut },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/market" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const now = m.nowMs(ctx);
    const limit: usize = @intCast(std.math.clamp(in.limit orelse 100, 1, 200));
    const seed = if (in.seed) |s| (if (s.len > 0) in.seed else null) else null;
    const page = try ctx.query(m.Offer, .{
        .where = .{ .state = "open", .expires_at = .{ .gte = now }, .seed = bf.given(seed) },
        .order_by = .at,
        .desc = true,
        .limit = limit,
    });
    const out = try ctx.arena.alloc(m.OfferOut, page.items.len);
    for (page.items, out) |o, *x| x.* = try m.offerOut(ctx, o, now);
    return .{ .offers = out };
}
