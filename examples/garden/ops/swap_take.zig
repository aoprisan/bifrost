//! swap.take

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");
const post = @import("swap_post.zig");

pub const Op = bf.op(.{
    .name = "swap.take",
    .doc = "Complete someone's open swap with a seed of yours (of the country and rarity it asks for, if any). One taker wins it; the answer carries the seed you get, and it waits in your inbox's `taken` until acknowledged.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8, seed: []const u8, species: ?bf.Json = null, seedCountry: ?[]const u8 = null, want: ?[]const u8 = null, wantTier: ?i64 = null },
    .Output = m.SwapOut,
    .Errors = error{ Invalid, NotFound, Conflict },
    .http = .{ .method = .POST, .path = "/v1/swaps/{id}/take", .idempotency = .optional, .errors = .{ .Invalid = 400, .NotFound = 404, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    if (!m.validSeed(in.seed)) return ctx.fail(error.Invalid, "that isn’t a seed");
    const g = (try ctx.read(m.Gardener, me)) orelse return error.StoreFailed;
    const country = g.country orelse return ctx.fail(error.Invalid, "the server doesn’t know your country yet");
    if (!try m.speciesOk(ctx, in.species)) return ctx.fail(error.Invalid, "that species row can’t travel");
    const seed_country = try post.countryOr(ctx, in.seedCountry, country);
    var w = (try ctx.read(m.Swap, in.id)) orelse return ctx.fail(error.NotFound, "no such swap");
    if (std.mem.eql(u8, w.owner, me)) return ctx.fail(error.Conflict, "that’s your own swap");
    if (w.want) |want| if (!std.mem.eql(u8, want, seed_country orelse country)) return ctx.fail(error.Conflict, "that swap wants a seed from somewhere else");
    if (w.want_tier) |t| if (t != m.seedTier(in.seed)) return ctx.fail(error.Conflict, "that swap wants a seed of another rarity");
    if (!std.mem.eql(u8, w.state, "open"))
        return ctx.fail(error.Conflict, if (std.mem.eql(u8, w.state, "done")) "someone got there first" else "that swap was taken back");
    w.state = "done";
    w.taker = me;
    w.taker_country = country;
    w.taker_seed = in.seed;
    w.taker_species = if (in.species) |sp| (if (sp.value == .null) null else sp) else null;
    w.taker_seed_country = seed_country;
    w.settled_at = m.nowMs(ctx);
    ctx.update(m.Swap, w.id, w) catch |err| return switch (err) {
        error.NotFound => ctx.fail(error.NotFound, "no such swap"),
        else => |e| e,
    };
    try ctx.notify(null, .{ .type = "market" });
    try ctx.notify(w.owner, .{ .type = "inbox" });
    return m.swapOut(ctx, w);
}
