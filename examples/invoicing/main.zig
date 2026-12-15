//! Reference app from agent-contract/reference-app/invoicing.md.
//! Grow this one operation at a time; each op later moves to its own file under ops/.
//!
//! The reference-app spec was not available when customer.create and customer.search
//! were written; their shapes are provisional (docs/DECISIONS.md).

const std = @import("std");
const bf = @import("bifrost");

pub const Currency = enum { EUR, RON, USD };
pub const Line = struct { description: []const u8, amount_cents: u64 };

pub const Customer = struct {
    pub const id_prefix = "cus";
    id: []const u8 = "",
    name: []const u8,
    vat_code: ?[]const u8 = null,
    currency: Currency = .EUR,
};

pub const Invoice = struct {
    pub const id_prefix = "inv";
    id: []const u8 = "",
    customer_id: []const u8,
    lines: []const Line,
    currency: Currency,
    total_cents: u64,
    status: enum { draft, issued } = .draft,
};

pub const CreateCustomer = bf.op(.{
    .name = "customer.create",
    .doc = "Create a customer. The currency is the one all their invoices must use.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { name: []const u8, vat_code: ?[]const u8 = null, currency: Currency = .EUR },
    .Output = struct { customer_id: []const u8 },
    .Errors = error{},
});

pub fn createCustomer(ctx: *bf.Ctx, in: CreateCustomer.Input) CreateCustomer.Result {
    const id = try ctx.insert(Customer, .{ .name = in.name, .vat_code = in.vat_code, .currency = in.currency });
    return .{ .customer_id = id };
}

pub const SearchCustomers = bf.op(.{
    .name = "customer.search",
    .doc = "Find customers whose name or VAT code contains the query (case-insensitive). Returns at most 20 matches.",
    .effects = &.{.read},
    .Input = struct { query: []const u8 },
    .Output = struct { customers: []const Customer },
    .Errors = error{},
});

pub fn searchCustomers(ctx: *bf.Ctx, in: SearchCustomers.Input) SearchCustomers.Result {
    const all = try ctx.list(Customer, 1000);
    var out: std.ArrayList(Customer) = .empty;
    for (all) |c| {
        if (out.items.len == 20) break;
        const hit = std.ascii.findIgnoreCase(c.name, in.query) != null or
            (if (c.vat_code) |v| std.ascii.findIgnoreCase(v, in.query) != null else false);
        if (hit) try out.append(ctx.arena, c);
    }
    return .{ .customers = out.items };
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

    const id = try ctx.insert(Invoice, .{
        .customer_id = customer.id,
        .lines = in.lines,
        .currency = in.currency,
        .total_cents = total,
    });
    return .{ .invoice_id = id, .total_cents = total };
}

pub fn main(init: std.process.Init) !void {
    const auto_approve = if (init.environ_map.get("AGENT_CONTRACT_AUTO_APPROVE")) |v| std.mem.eql(u8, v, "1") else false;
    try bf.serve(init.io, init.gpa, .{
        .{ CreateCustomer, createCustomer },
        .{ SearchCustomers, searchCustomers },
        .{ CreateInvoice, createInvoice },
    }, .{
        .auto_approve = auto_approve,
        .info = .{
            .name = "invoicing",
            .description = "Reference invoicing app for the agent contract: customers and draft invoices, amounts in integer cents.",
            .version = "0.1.0",
        },
    });
}
