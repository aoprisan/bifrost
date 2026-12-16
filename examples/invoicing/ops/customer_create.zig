//! customer.create (provisional shape; see docs/DECISIONS.md).

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "customer.create",
    .doc = "Create a customer. The currency is the one all their invoices must use.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { name: []const u8, vat_code: ?[]const u8 = null, currency: m.Currency = .EUR },
    .Output = struct { customer_id: []const u8 },
    .Errors = error{},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const id = try ctx.insert(m.Customer, .{ .name = bf.untrusted(in.name), .vat_code = in.vat_code, .currency = in.currency });
    return .{ .customer_id = id };
}
