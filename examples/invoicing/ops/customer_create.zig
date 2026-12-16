//! customer.create

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "customer.create",
    .doc = "Create a customer. The currency is the one all their invoices must use; a VAT code, when given, must be unique.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .breaking = "currency is now required (agent-contract reference app)",
    .Input = struct {
        name: []const u8,
        currency: m.Currency,
        vat_code: ?[]const u8 = null,
        pub const constraints = .{ .name = .{ .min_len = 1, .max_len = 200 }, .vat_code = .{ .min_len = 1, .max_len = 64 } };
    },
    .Output = struct { customer_id: []const u8 },
    .Errors = error{DuplicateVatCode},
    .next = .{ .DuplicateVatCode = .{ .op = "customer.search", .why = "find the customer that already has this VAT code" } },
    .paths = .{ .DuplicateVatCode = "/vat_code" },
    .http = .{ .method = .POST, .path = "/customers", .status = 201, .errors = .{ .DuplicateVatCode = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (in.vat_code) |vat| {
        const same = try m.page(ctx, m.Customer, null, 1, struct {
            vat: []const u8,
            pub fn keep(f: @This(), c: m.Customer) bool {
                return if (c.vat_code) |v| std.ascii.eqlIgnoreCase(v, f.vat) else false;
            }
        }{ .vat = vat });
        if (same.items.len > 0) return error.DuplicateVatCode;
    }
    const id = try ctx.insert(m.Customer, .{ .name = bf.untrusted(in.name), .vat_code = in.vat_code, .currency = in.currency });
    return .{ .customer_id = id };
}

test "customer.create: a VAT code is unique" {
    var h = try bf.testing.Harness(@import("../ops.zig").all).init(std.testing.allocator);
    defer h.deinit();
    _ = try h.call("customer.create", .{ .name = "A", .currency = "RON", .vat_code = "RO1" }, .{ .key = "a" });
    const r = try h.call("customer.create", .{ .name = "B", .currency = "RON", .vat_code = "ro1" }, .{ .key = "b" });
    try std.testing.expectEqualStrings("duplicate_vat_code", r.errorCode().?);
}
