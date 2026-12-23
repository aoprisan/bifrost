//! seed.take

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "seed.take",
    .doc = "Take packets from the shelf. Nobody can take more than are there; the last packet takes the seed off the shelf.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8, packets: i64 = 1 },
    .Output = struct { taken: i64, left: i64 },
    .Errors = error{ NoSuchSeed, Invalid, NotEnough },
    .next = .{ .NoSuchSeed = .{ .op = "seed.list", .why = "see what is on the shelf" } },
    .http = .{ .method = .POST, .path = "/api/seeds/{id}/take", .idempotency = .optional, .errors = .{ .NoSuchSeed = 404, .Invalid = 400, .NotEnough = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (in.packets < 1) return ctx.fail(error.Invalid, "take one packet or more");
    var seed = (try ctx.read(m.Seed, in.id)) orelse return ctx.fail(error.NoSuchSeed, "those seeds are gone");
    if (in.packets > seed.packets) return ctx.fail(error.NotEnough, try std.fmt.allocPrint(ctx.arena, "only {d} left", .{seed.packets}));
    seed.packets -= in.packets;
    if (seed.packets == 0) try m.drop(ctx, m.Seed, seed.id) else try m.save(ctx, m.Seed, seed);
    try ctx.notify(null, .{ .type = "seeds" });
    return .{ .taken = in.packets, .left = seed.packets };
}
