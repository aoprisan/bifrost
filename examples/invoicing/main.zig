//! Reference app from agent-contract/reference-app/invoicing.md.
//! Grow this one operation at a time; each op later moves to its own file under ops/.

const std = @import("std");
const bf = @import("bifrost");

pub const Currency = enum { EUR, RON, USD };
pub const Line = struct { description: []const u8, amount_cents: u64 };

const Customer = struct { id: []const u8, name: []const u8, currency: Currency };

pub const SearchCustomers = bf.op(.{
    .name = "customer.search",
    .doc = "Find customers by name or VAT code. Returns at most 20 matches.",
    .effects = &.{.read},
    .Input = struct { query: []const u8 },
    .Output = struct { customers: []const Customer },
    .Errors = error{},
});

pub fn searchCustomers(ctx: *bf.Ctx, in: SearchCustomers.Input) SearchCustomers.Result {
    _ = ctx;
    _ = in;
    // TODO(M3): query the store.
    return .{ .customers = &.{} };
}

pub const CreateInvoice = bf.op(.{
    .name = "invoice.create",
    .doc = "Create a draft invoice for an existing customer. Amounts are integer cents.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct {
        customer_id: []const u8,
        lines: []const Line,
        currency: Currency = .EUR,
    },
    .Output = struct { invoice_id: []const u8, total_cents: u64 },
    .Errors = error{ CustomerNotFound, CurrencyMismatch },
    .next = .{
        .CustomerNotFound = .{ .op = "customer.search", .why = "find the id by name or VAT code" },
        .CurrencyMismatch = .{ .op = "customer.search", .why = "check the customer's currency" },
    },
    .paths = .{ .CustomerNotFound = "/customer_id", .CurrencyMismatch = "/currency" },
});

pub fn createInvoice(ctx: *bf.Ctx, in: CreateInvoice.Input) CreateInvoice.Result {
    const customer = (try ctx.read(Customer, in.customer_id)) orelse return error.CustomerNotFound;
    if (customer.currency != in.currency) return error.CurrencyMismatch;

    var total: u64 = 0;
    for (in.lines) |l| total += l.amount_cents;

    const id = try ctx.write(.insert, .{ .customer_id = customer.id, .total_cents = total });
    return .{ .invoice_id = id, .total_cents = total };
}

pub fn main(init: std.process.Init) !void {
    try bf.serve(init.io, init.gpa, .{
        .{ CreateInvoice, createInvoice },
        .{ SearchCustomers, searchCustomers },
    }, .{});
}
