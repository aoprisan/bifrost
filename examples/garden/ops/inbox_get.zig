//! inbox.get

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "inbox.get",
    .doc = "What has happened to the caller's trades that their device has not applied yet: offers sold (collect the petals), offers expired (take the seeds back) and offers bought (take the seeds). Reported until acknowledged.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct { sales: []const m.OfferOut, expired: []const m.OfferOut, purchases: []const m.OfferOut },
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
    return .{ .sales = sales.items, .expired = expired.items, .purchases = purchases.items };
}
