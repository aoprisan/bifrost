//! purchase.create

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "purchase.create",
    .doc = "Buy units of a good at the catalogue's price: the money goes to the good's issuer, and units that did not exist go to the player. The player, the game's server or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { trader_id: []const u8, symbol: []const u8, qty: i64 },
    .Output = struct { trader_id: []const u8, symbol: []const u8, qty: i64, unit_price_cents: i64, total_cents: i64, tx_id: []const u8, position_qty: i64, units_outstanding: i64, available: ?i64 },
    .Errors = error{ Forbidden, UnknownTrader, UnknownSymbol, BadRequest, NotInCatalog, CatalogExhausted, InsufficientFunds, BalanceCap },
    .next = .{ .NotInCatalog = .{ .op = "catalog.list", .why = "see what is for sale" } },
    .paths = .{ .BadRequest = "/qty", .NotInCatalog = "/symbol" },
    .http = .{ .method = .POST, .path = "/api/v1/economy/purchases", .status = 201, .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownTrader = 404, .UnknownSymbol = 404, .BadRequest = 400, .NotInCatalog = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    _ = try m.actFor(ctx, in.trader_id, true);
    const symbol = (try m.code(ctx.arena, in.symbol, 12)) orelse return error.UnknownSymbol;
    const good = (try ctx.read(m.Good, symbol)) orelse return error.UnknownSymbol;
    if (in.qty < 1) return ctx.fail(error.BadRequest, "buy one unit or more");
    var item = (try ctx.read(m.CatalogItem, symbol)) orelse return error.NotInCatalog;
    if (item.available) |left| if (in.qty > left) return ctx.fail(error.CatalogExhausted, try m.print(ctx, "{d} left", .{left}));
    // No wallet holds more than `max_cents`, so nobody can pay more than that either.
    const total = m.times(in.qty, item.price_cents) orelse return ctx.fail(error.InsufficientFunds, "no wallet holds that much");
    const paid = try m.pay(ctx, .{ .from = in.trader_id, .to = try m.issuerOf(ctx, symbol), .cents = total, .out = .purchase, .in = .purchase, .symbol = symbol, .memo = try m.print(ctx, "{d} x {s}", .{ in.qty, symbol }) });
    const position = try m.issue(ctx, good, in.trader_id, in.qty, total);
    item.issued += in.qty;
    if (item.available) |*left| left.* -= in.qty;
    try m.save(ctx, m.CatalogItem, item);
    const receipt: Op.Output = .{
        .trader_id = in.trader_id,
        .symbol = symbol,
        .qty = in.qty,
        .unit_price_cents = item.price_cents,
        .total_cents = total,
        .tx_id = paid.tx_id,
        .position_qty = position,
        .units_outstanding = good.issued + in.qty - good.consumed,
        .available = item.available,
    };
    try m.tell(ctx, "purchased", receipt);
    return receipt;
}
