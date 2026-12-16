//! offer.post

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "offer.post",
    .doc = "Put seeds on the market for petals. The seeds already left the seller's tray on their device; the server only holds the offer, for fourteen days.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { seed: []const u8, count: i64, price: i64, species: ?bf.Json = null },
    .Output = m.OfferOut,
    .Errors = error{ Invalid, Conflict },
    .http = .{ .method = .POST, .path = "/v1/offers", .idempotency = .optional, .errors = .{ .Invalid = 400, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const now = m.nowMs(ctx);
    if (!m.validSeed(in.seed)) return ctx.fail(error.Invalid, "that isn’t a seed");
    if (in.count < 1 or in.count > m.max_offer_seeds)
        return ctx.fail(error.Invalid, std.fmt.comptimePrint("offer between 1 and {d} seeds", .{m.max_offer_seeds}));
    if (in.price < 0 or in.price > m.max_offer_petals)
        return ctx.fail(error.Invalid, std.fmt.comptimePrint("ask between 0 and {d} petals", .{m.max_offer_petals}));
    var species = in.species;
    if (species) |sp| switch (sp.value) {
        .null => species = null,
        .object => if ((try std.json.Stringify.valueAlloc(ctx.arena, sp.value, .{})).len > m.max_species_json)
            return ctx.fail(error.Invalid, "that species row can’t travel"),
        else => return ctx.fail(error.Invalid, "that species row can’t travel"),
    };
    var open: usize = 0;
    for (try ctx.find(m.Offer, "seller", me, 100_000)) |o| {
        if (std.mem.eql(u8, m.stateOf(o, now), "open")) open += 1;
    }
    if (open >= m.max_open_offers)
        return ctx.fail(error.Conflict, std.fmt.comptimePrint("{d} offers open already — wait for one to sell", .{m.max_open_offers}));
    const offer: m.Offer = .{ .seller = me, .seed = in.seed, .count = in.count, .price = in.price, .species = species, .at = now, .expires_at = now + m.offer_lifetime_ms };
    const id = try ctx.insert(m.Offer, offer);
    try ctx.notify(null, .{ .type = "market" });
    var saved = offer;
    saved.id = id;
    return m.offerOut(ctx, saved, now);
}
