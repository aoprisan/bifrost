//! catalog.set

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "catalog.set",
    .doc = "Sell a good at a price, or change the price or how many units are left to sell; without `available` it never runs out. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { symbol: []const u8, price_cents: i64, available: ?i64 = null, note: ?[]const u8 = null },
    .Output = struct { symbol: []const u8, price_cents: i64, available: ?i64, issued: i64, note: ?[]const u8 },
    .Errors = error{ Forbidden, UnknownSymbol, BadRequest },
    .next = .{ .UnknownSymbol = .{ .op = "good.create", .why = "list the good first" } },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/catalog", .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownSymbol = 404, .BadRequest = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    if (!m.isAmount(in.price_cents)) return ctx.fail(error.BadRequest, "a price is one cent or more");
    if ((in.available orelse 0) < 0) return ctx.fail(error.BadRequest, "available is zero or more");
    const symbol = (try m.code(ctx.arena, in.symbol, 12)) orelse return error.UnknownSymbol;
    if (try ctx.read(m.Good, symbol) == null) return error.UnknownSymbol;
    var item: m.CatalogItem = .{ .price_cents = in.price_cents, .available = in.available, .note = m.clean(in.note, 140) };
    if (try ctx.read(m.CatalogItem, symbol)) |before| {
        item.id = symbol;
        item.issued = before.issued;
        try m.save(ctx, m.CatalogItem, item);
    } else try m.add(ctx, m.CatalogItem, symbol, item);
    return .{ .symbol = symbol, .price_cents = item.price_cents, .available = item.available, .issued = item.issued, .note = item.note };
}
