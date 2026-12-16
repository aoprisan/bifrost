//! offer.withdraw

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "offer.withdraw",
    .doc = "Take one of your offers back while nobody has bought it; withdrawing a withdrawn offer is fine.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.OfferOut,
    .Errors = error{ NotFound, Conflict },
    .http = .{ .method = .DELETE, .path = "/v1/offers/{id}", .idempotency = .optional, .errors = .{ .NotFound = 404, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const now = m.nowMs(ctx);
    var o = (try ctx.read(m.Offer, in.id)) orelse return ctx.fail(error.NotFound, "no such offer");
    if (!std.mem.eql(u8, o.seller, me)) return ctx.fail(error.NotFound, "no such offer");
    const state = m.stateOf(o, now);
    if (std.mem.eql(u8, state, "withdrawn")) return m.offerOut(ctx, o, now);
    if (std.mem.eql(u8, state, "expired")) return ctx.fail(error.Conflict, "that offer ran out of time — its seeds are on their way back");
    if (!std.mem.eql(u8, state, "open")) return ctx.fail(error.Conflict, "someone has already bought it");
    o.state = "withdrawn";
    o.settled_at = now;
    o.seller_acked = true;
    ctx.update(m.Offer, o.id, o) catch |err| return switch (err) {
        error.NotFound => ctx.fail(error.NotFound, "no such offer"),
        else => |e| e,
    };
    try ctx.notify(null, .{ .type = "market" });
    return m.offerOut(ctx, o, now);
}
