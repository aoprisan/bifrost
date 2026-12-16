//! swap.post

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "swap.post",
    .doc = "Put up one seed for a swap (three open at most), of its own country (the caller's when none is given); it may ask for a seed of a country, of a rarity (1 = Common), or both.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { seed: []const u8, species: ?bf.Json = null, seedCountry: ?[]const u8 = null, want: ?[]const u8 = null, wantTier: ?i64 = null },
    .Output = m.SwapOut,
    .Errors = error{ Invalid, Conflict },
    .http = .{ .method = .POST, .path = "/v1/swaps", .idempotency = .optional, .errors = .{ .Invalid = 400, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    if (!m.validSeed(in.seed)) return ctx.fail(error.Invalid, "that isn’t a seed");
    const g = (try ctx.read(m.Gardener, me)) orelse return error.StoreFailed;
    const country = g.country orelse return ctx.fail(error.Invalid, "the server doesn’t know your country yet");
    const seed_country = try countryOr(ctx, in.seedCountry, country);
    var want: ?[]const u8 = null;
    if (in.want) |w| if (std.mem.trim(u8, w, " ").len > 0) {
        want = (try m.cleanCountry(ctx.arena, w)) orelse return ctx.fail(error.Invalid, "that isn’t a country");
    };
    if (in.wantTier) |t| if (t < 1 or t > 9) return ctx.fail(error.Invalid, "that isn’t a rarity");
    if (!try m.speciesOk(ctx, in.species)) return ctx.fail(error.Invalid, "that species row can’t travel");
    var open: usize = 0;
    for (try ctx.find(m.Swap, "owner", me, 1_000_000)) |w| {
        if (std.mem.eql(u8, w.state, "open")) open += 1;
    }
    if (open >= m.max_open_swaps) return ctx.fail(error.Conflict, std.fmt.comptimePrint("{d} swaps open already — cancel one, or wait", .{m.max_open_swaps}));
    var w: m.Swap = .{
        .owner = me,
        .country = country,
        .seed = in.seed,
        .species = if (in.species) |sp| (if (sp.value == .null) null else sp) else null,
        .want = want,
        .want_tier = in.wantTier,
        .seed_country = seed_country,
        .at = m.nowMs(ctx),
    };
    w.id = try ctx.insert(m.Swap, w);
    try ctx.notify(null, .{ .type = "market" });
    return m.swapOut(ctx, w);
}

/// A seed's own country when it is not `mine`: null when absent, blank or `mine`;
/// `error.Invalid` when it is not a country.
pub fn countryOr(ctx: *bf.Ctx, given: ?[]const u8, mine: []const u8) !?[]const u8 {
    const t = std.mem.trim(u8, given orelse return null, " ");
    if (t.len == 0) return null;
    const c = (try m.cleanCountry(ctx.arena, t)) orelse return ctx.fail(error.Invalid, "that isn’t a country");
    return if (std.mem.eql(u8, c, mine)) null else c;
}
