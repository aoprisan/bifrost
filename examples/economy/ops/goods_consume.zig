//! goods.consume

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "goods.consume",
    .doc = "Use up units a player holds. They cease to exist, and no money moves. The player, the game's server or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { trader_id: []const u8, symbol: []const u8, qty: i64 },
    .Output = struct { trader_id: []const u8, symbol: []const u8, qty: i64, position_qty: i64, units_outstanding: i64 },
    .Errors = error{ Forbidden, UnknownTrader, UnknownSymbol, BadRequest, InsufficientInventory },
    .next = .{ .InsufficientInventory = .{ .op = "player.inventory", .why = "see what they hold" } },
    .paths = .{ .BadRequest = "/qty", .UnknownSymbol = "/symbol" },
    .http = .{ .method = .POST, .path = "/api/v1/economy/consume", .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownTrader = 404, .UnknownSymbol = 404, .BadRequest = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    _ = try m.actFor(ctx, in.trader_id, true);
    const symbol = (try m.code(ctx.arena, in.symbol, 12)) orelse return error.UnknownSymbol;
    const good = (try ctx.read(m.Good, symbol)) orelse return error.UnknownSymbol;
    if (in.qty < 1) return ctx.fail(error.BadRequest, "use one unit or more");
    const held = try m.held(ctx, in.trader_id, symbol);
    if (held < in.qty) return ctx.fail(error.InsufficientInventory, try m.print(ctx, "need {d} {s}, they hold {d}", .{ in.qty, symbol, held }));
    const taken = try m.take(ctx, good, in.trader_id, in.qty);
    const receipt: Op.Output = .{ .trader_id = in.trader_id, .symbol = symbol, .qty = in.qty, .position_qty = taken.left, .units_outstanding = good.issued - good.consumed - in.qty };
    try m.tell(ctx, "consumed", receipt);
    return receipt;
}
