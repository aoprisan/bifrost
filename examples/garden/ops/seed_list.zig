//! seed.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "seed.list",
    .doc = "The seeds on the shelf that still have packets, newest first.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct { seeds: []const m.SeedOut },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/seeds" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const page = try ctx.query(m.Seed, .{ .order_by = .added_at, .desc = true, .limit = m.max_seeds });
    const out = try ctx.arena.alloc(m.SeedOut, page.items.len);
    for (page.items, out) |s, *o| o.* = try m.seedOut(ctx, s);
    return .{ .seeds = out };
}
