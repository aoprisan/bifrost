//! seed.give

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "seed.give",
    .doc = "Put packets of seed on the shelf for anyone to take, with when to sow them if the packet says.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { name: []const u8, packets: i64 = 1, sow: ?[]const u8 = null },
    .Output = m.SeedOut,
    .Errors = error{ Invalid, Full },
    .http = .{ .method = .POST, .path = "/api/seeds", .status = 201, .idempotency = .optional, .errors = .{ .Invalid = 400, .Full = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const name = (try m.clean(ctx.arena, in.name, 60)) orelse return ctx.fail(error.Invalid, "name the seed in 1 to 60 characters");
    if (in.packets < 1 or in.packets > 100) return ctx.fail(error.Invalid, "give 1 to 100 packets");
    if ((try ctx.list(m.Seed, m.max_seeds)).len == m.max_seeds) return ctx.fail(error.Full, "the shelf is full");
    const sow = if (in.sow) |s| try m.clean(ctx.arena, s, 40) else null;
    var seed: m.Seed = .{
        .name = bf.untrusted(name),
        .sow = if (sow) |s| bf.untrusted(s) else null,
        .packets = in.packets,
        .given_by = ctx.caller().?,
        .added_at = m.nowMs(ctx),
    };
    seed.id = try ctx.insert(m.Seed, seed);
    try ctx.notify(null, .{ .type = "seeds" });
    return m.seedOut(ctx, seed);
}
