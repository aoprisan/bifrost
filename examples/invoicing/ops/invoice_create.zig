//! invoice.create

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "invoice.create",
    .doc = "Create a draft invoice for an existing customer, in the customer's currency. Amounts are integer cents; total_cents is the sum of the lines.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct {
        customer_id: []const u8,
        lines: []const m.Line,
        currency: m.Currency = .EUR,
        pub const constraints = .{ .lines = .{ .min_items = 1, .max_items = 100 } };
    },
    .Output = struct { invoice_id: []const u8, total_cents: u64 },
    .Errors = error{ CustomerNotFound, CurrencyMismatch },
    .next = .{
        .CustomerNotFound = .{ .op = "customer.search", .why = "find the id by name or VAT code" },
        .CurrencyMismatch = .{ .op = "customer.search", .why = "check the customer's currency" },
    },
    .paths = .{ .CustomerNotFound = "/customer_id", .CurrencyMismatch = "/currency" },
    .http = .{ .method = .POST, .path = "/invoices", .status = 201, .location = "/invoices/{invoice_id}" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const customer = (try ctx.read(m.Customer, in.customer_id)) orelse return error.CustomerNotFound;
    if (customer.currency != in.currency) return error.CurrencyMismatch;

    var total: u64 = 0;
    for (in.lines) |l| total += l.amount_cents;

    const id = try ctx.insert(m.Invoice, .{
        .customer_id = customer.id,
        .lines = in.lines,
        .currency = in.currency,
        .total_cents = total,
    });
    return .{ .invoice_id = id, .total_cents = total };
}

const std = @import("std");
const app = @import("../ops.zig");

test "invoice.create: unknown customer points to customer.search" {
    var h = try bf.testing.Harness(app.all).init(std.testing.allocator);
    defer h.deinit();
    const r = try h.call("invoice.create", .{ .customer_id = "cus_nope", .lines = .{.{ .description = "x", .amount_cents = 1 }} }, .{ .key = "t1" });
    try std.testing.expectEqual(@as(u16, 422), r.status);
    try std.testing.expectEqualStrings("customer_not_found", r.errorCode().?);
}

test "invoice.create: plan applies nothing, commit applies the planned invoice" {
    var h = try bf.testing.Harness(app.all).init(std.testing.allocator);
    defer h.deinit();
    const c = try h.call("customer.create", .{ .name = "Acme", .currency = "RON" }, .{ .key = "c1" });
    const customer_id = c.data().?.object.get("customer_id").?.string;
    const before = try h.recordCount();

    const input = .{ .customer_id = customer_id, .currency = "RON", .lines = .{.{ .description = "work", .amount_cents = 1200 }} };
    const p = try h.call("invoice.create", input, .{ .mode = .plan, .key = "i1" });
    try std.testing.expectEqual(@as(i64, 1200), p.data().?.object.get("total_cents").?.integer);
    try std.testing.expectEqual(before, try h.recordCount());

    const done = try h.commit("invoice.create", p, "i1");
    try std.testing.expectEqualStrings(p.data().?.object.get("invoice_id").?.string, done.data().?.object.get("invoice_id").?.string);
    try std.testing.expectEqual(before + 1, try h.recordCount());
}
