//! player.inventory

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "player.inventory",
    .doc = "The goods a player holds, and what those units cost. The player, the game's server or the operator.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct { trader_id: []const u8 },
    .Output = struct { trader_id: []const u8, inventory: []const Item },
    .Errors = error{ Forbidden, UnknownTrader },
    .http = .{ .method = .GET, .path = "/api/v1/economy/players/{trader_id}/inventory", .errors = .{ .Forbidden = 403, .UnknownTrader = 404 } },
});
const Item = struct { symbol: []const u8, qty: i64, reserved_shares: i64 = 0, free_shares: i64, cost_cents: i64 };

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    _ = try m.actFor(ctx, in.trader_id, true);
    const held = try ctx.query(m.Holding, .{ .where = .{ .player = in.trader_id }, .order_by = .symbol, .limit = 1000 });
    const items = try ctx.arena.alloc(Item, held.items.len);
    for (held.items, items) |h, *o| o.* = .{ .symbol = h.symbol, .qty = h.qty, .free_shares = h.qty, .cost_cents = h.cost_cents };
    return .{ .trader_id = in.trader_id, .inventory = items };
}
