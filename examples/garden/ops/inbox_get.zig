//! inbox.get

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "inbox.get",
    .doc = "What has happened that the caller's device has not applied yet: offers sold, expired and bought; their swaps someone completed, and others' they completed; friends' daily gifts; presents bought for them. Reported until acknowledged.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct {
        sales: []const m.OfferOut,
        expired: []const m.OfferOut,
        purchases: []const m.OfferOut,
        swaps: []const m.SwapOut,
        taken: []const m.SwapOut,
        gifts: []const m.GiftOut,
        presents: []const m.PresentOut,
    },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/inbox" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const now = m.nowMs(ctx);
    var sales: std.ArrayList(m.OfferOut) = .empty;
    var expired: std.ArrayList(m.OfferOut) = .empty;
    var purchases: std.ArrayList(m.OfferOut) = .empty;
    for (try ctx.find(m.Offer, "seller", me, 100_000)) |o| {
        if (o.seller_acked) continue;
        const state = m.stateOf(o, now);
        if (std.mem.eql(u8, state, "sold")) try sales.append(ctx.arena, try m.offerOut(ctx, o, now));
        if (std.mem.eql(u8, state, "expired")) try expired.append(ctx.arena, try m.offerOut(ctx, o, now));
    }
    for (try ctx.find(m.Offer, "buyer", me, 100_000)) |o| {
        if (!o.buyer_acked and std.mem.eql(u8, o.state, "sold")) try purchases.append(ctx.arena, try m.offerOut(ctx, o, now));
    }
    var swaps: std.ArrayList(m.SwapOut) = .empty;
    for (try ctx.find(m.Swap, "owner", me, 1_000_000)) |w|
        if (std.mem.eql(u8, w.state, "done") and !w.owner_acked) try swaps.append(ctx.arena, try m.swapOut(ctx, w));
    var taken: std.ArrayList(m.SwapOut) = .empty;
    for (try ctx.find(m.Swap, "taker", me, 1_000_000)) |w| {
        if (taken.items.len == m.max_taken_reported) break;
        if (std.mem.eql(u8, w.state, "done") and !w.taker_acked) try taken.append(ctx.arena, try m.swapOut(ctx, w));
    }
    var gifts: std.ArrayList(m.GiftOut) = .empty;
    for (try ctx.find(m.Gift, "recipient", me, 1_000_000)) |x| if (!x.acked) {
        const from = try ctx.read(m.Gardener, x.giver);
        try gifts.append(ctx.arena, .{ .id = x.id, .from = x.giver, .fromName = if (from) |f| f.name else "", .day = x.day, .at = x.at });
    };
    var presents: std.ArrayList(m.PresentOut) = .empty;
    for (try ctx.find(m.Present, "recipient", me, 1_000_000)) |p| if (!p.acked) {
        const from = try ctx.read(m.Gardener, p.giver);
        try presents.append(ctx.arena, .{ .id = p.id, .from = p.giver, .fromName = if (from) |f| f.name else "", .basket = p.basket, .at = p.at });
    };
    return .{
        .sales = sales.items,
        .expired = expired.items,
        .purchases = purchases.items,
        .swaps = swaps.items,
        .taken = taken.items,
        .gifts = gifts.items,
        .presents = presents.items,
    };
}
