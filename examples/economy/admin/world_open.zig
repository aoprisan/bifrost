//! world.open

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "world.open",
    .doc = "Open the world with money in its treasury, and get the operator's and the game server's keys. On a world that is open, only makes new keys and withdraws the old ones.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { treasury_cents: i64 = 100_000_000_000 },
    .Output = struct { operator_key: []const u8, game_key: []const u8, minted_cents: i64 },
    .Errors = error{ InvalidAmount, InsufficientFunds, BalanceCap },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (try ctx.read(m.World, m.the_world) == null) {
        if (!m.isAmount(in.treasury_cents)) return ctx.fail(error.InvalidAmount, "an amount is one cent or more");
        try m.add(ctx, m.World, m.the_world, .{ .minted_cents = 0 });
        try m.add(ctx, m.Outbox, m.the_outbox, .{});
        try m.add(ctx, m.Wallet, m.treasury, .{ .kind = .treasury });
        try m.add(ctx, m.Wallet, m.venue, .{ .kind = .venue });
        _ = try m.mint(ctx, m.treasury, in.treasury_cents, "genesis");
    } else for ([_][]const u8{ m.operator, m.game }) |who| try ctx.revokeCredentials(who);
    const world = (try ctx.read(m.World, m.the_world)) orelse return error.StoreFailed;
    return .{ .operator_key = try ctx.issueCredential(m.operator), .game_key = try ctx.issueCredential(m.game), .minted_cents = world.minted_cents };
}
