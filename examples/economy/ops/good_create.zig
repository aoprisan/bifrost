//! good.create

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "good.create",
    .doc = "List a good, so it can be sold, made and held. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { symbol: []const u8, name: ?[]const u8 = null, unit: []const u8 = "unit" },
    .Output = struct { symbol: []const u8, name: []const u8, unit: []const u8 },
    .Errors = error{ Forbidden, InvalidSymbol, SymbolTaken },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/goods", .status = 201, .idempotency = .optional, .errors = .{ .Forbidden = 403, .InvalidSymbol = 400, .SymbolTaken = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const symbol = (try m.code(ctx.arena, in.symbol, 12)) orelse return ctx.fail(error.InvalidSymbol, "a symbol is 1 to 12 letters, digits, '-' and '_'");
    if (try ctx.read(m.Good, symbol) != null) return error.SymbolTaken;
    const name = m.clean(in.name, 64) orelse symbol;
    const unit = m.clean(in.unit, 16) orelse "unit";
    try m.add(ctx, m.Good, symbol, .{ .name = name, .unit = unit });
    try m.add(ctx, m.Wallet, try m.issuerOf(ctx, symbol), .{ .kind = .issuer });
    try m.tell(ctx, "listed", .{ .symbol = symbol, .name = name, .unit = unit });
    return .{ .symbol = symbol, .name = name, .unit = unit };
}
