//! catalog.remove

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "catalog.remove",
    .doc = "Stop selling a good. What was sold stays with whoever holds it. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { symbol: []const u8 },
    .Output = struct { symbol: []const u8, price_cents: i64, available: ?i64, issued: i64, note: ?[]const u8 },
    .Errors = error{ Forbidden, NotInCatalog },
    .http = .{ .method = .DELETE, .path = "/api/v1/economy/admin/catalog/{symbol}", .status = 200, .idempotency = .optional, .errors = .{ .Forbidden = 403, .NotInCatalog = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const symbol = (try m.code(ctx.arena, in.symbol, 12)) orelse return error.NotInCatalog;
    const item = (try ctx.read(m.CatalogItem, symbol)) orelse return error.NotInCatalog;
    ctx.delete(m.CatalogItem, symbol) catch return error.StoreFailed;
    return .{ .symbol = symbol, .price_cents = item.price_cents, .available = item.available, .issued = item.issued, .note = item.note };
}
