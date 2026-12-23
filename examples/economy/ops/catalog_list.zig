//! catalog.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "catalog.list",
    .doc = "What the world sells, at what price, and how much of it is left (null: it never runs out).",
    .effects = &.{.read},
    .Input = struct {},
    .Output = struct { items: []const Item },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/v1/economy/catalog" },
});
const Item = struct { symbol: []const u8, price_cents: i64, available: ?i64, issued: i64, note: ?[]const u8 };

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const all = try ctx.list(m.CatalogItem, 1000);
    const out = try ctx.arena.alloc(Item, all.len);
    for (all, out) |i, *o| o.* = .{ .symbol = i.id, .price_cents = i.price_cents, .available = i.available, .issued = i.issued, .note = i.note };
    return .{ .items = out };
}
