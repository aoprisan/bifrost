//! offer.buy

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "offer.buy",
    .doc = "Buy an open offer. Exactly one buyer wins it; the answer is the offer, sold, for the buyer's device to apply and then acknowledge in the inbox.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.OfferOut,
    .Errors = error{ NotFound, Conflict },
    .http = .{ .method = .POST, .path = "/v1/offers/{id}/buy", .idempotency = .optional, .errors = .{ .NotFound = 404, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const now = m.nowMs(ctx);
    var o = (try ctx.read(m.Offer, in.id)) orelse return ctx.fail(error.NotFound, "no such offer");
    if (std.mem.eql(u8, o.seller, me)) return ctx.fail(error.Conflict, "that’s your own offer");
    const state = m.stateOf(o, now);
    if (!std.mem.eql(u8, state, "open")) return ctx.fail(error.Conflict, if (std.mem.eql(u8, state, "sold"))
        "someone got there first"
    else if (std.mem.eql(u8, state, "expired"))
        "that offer ran out of time"
    else
        "that offer was withdrawn");
    o.state = "sold";
    o.buyer = me;
    o.settled_at = now;
    ctx.update(m.Offer, o.id, o) catch |err| return switch (err) {
        error.NotFound => ctx.fail(error.NotFound, "no such offer"),
        else => |e| e,
    };
    try ctx.notify(null, .{ .type = "market" });
    try ctx.notify(o.seller, .{ .type = "inbox" });
    return m.offerOut(ctx, o, now);
}
