//! invoice.list

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Item = struct { invoice_id: []const u8, customer_id: []const u8, total_cents: u64, status: m.Status };

pub const Op = bf.op(.{
    .name = "invoice.list",
    .doc = "List invoices in id order, optionally for one customer. Pass the envelope's next_cursor as cursor for the next page.",
    .effects = &.{.read},
    .Input = struct {
        customer_id: ?[]const u8 = null,
        cursor: ?[]const u8 = null,
        limit: u32 = 20,
        pub const constraints = .{ .limit = .{ .min = 1, .max = 50 } };
    },
    .Output = struct { items: []const Item, next_cursor: ?[]const u8 },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/invoices" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const p = try m.page(ctx, m.Invoice, in.cursor, in.limit, struct {
        customer_id: ?[]const u8,
        pub fn keep(f: @This(), i: m.Invoice) bool {
            return if (f.customer_id) |c| std.mem.eql(u8, c, i.customer_id) else true;
        }
    }{ .customer_id = in.customer_id });
    const items = try ctx.arena.alloc(Item, p.items.len);
    for (p.items, items) |i, *o| o.* = .{ .invoice_id = i.id, .customer_id = i.customer_id, .total_cents = i.total_cents, .status = i.status };
    return .{ .items = items, .next_cursor = p.next_cursor };
}
