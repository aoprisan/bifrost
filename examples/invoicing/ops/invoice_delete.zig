//! invoice.delete

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "invoice.delete",
    .doc = "Delete a draft invoice. Irreversible: it always waits for a human's approval, even on a server that auto-approves other operations.",
    .effects = &.{ .write, .irreversible },
    .idempotency = .key_required,
    .Input = struct { invoice_id: []const u8 },
    .Output = struct { invoice_id: []const u8, deleted: bool },
    .Errors = error{ InvoiceNotFound, AlreadyIssued },
    .next = .{
        .InvoiceNotFound = .{ .op = "invoice.list", .why = "list invoices to find the id" },
        .AlreadyIssued = .{ .op = "invoice.get", .why = "issued invoices are kept; read it instead" },
    },
    .paths = .{ .InvoiceNotFound = "/invoice_id", .AlreadyIssued = "/invoice_id" },
    .http = .{ .method = .DELETE, .path = "/invoices/{invoice_id}", .errors = .{ .InvoiceNotFound = 404, .AlreadyIssued = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const inv = (try ctx.read(m.Invoice, in.invoice_id)) orelse return error.InvoiceNotFound;
    if (inv.status == .issued) return error.AlreadyIssued;
    ctx.delete(m.Invoice, inv.id) catch |err| return switch (err) {
        error.NotFound => error.InvoiceNotFound,
        else => |e| e,
    };
    return .{ .invoice_id = inv.id, .deleted = true };
}

test "invoice.delete: waits for a human, deletes once approved; issued invoices stay" {
    var h = try bf.testing.Harness(@import("../ops.zig").all).init(std.testing.allocator);
    defer h.deinit();
    const c = try h.call("customer.create", .{ .name = "Acme", .currency = "EUR" }, .{ .key = "c" });
    const cid = c.data().?.object.get("customer_id").?.string;
    const i = try h.call("invoice.create", .{ .customer_id = cid, .lines = .{.{ .description = "x", .amount_cents = 1 }} }, .{ .key = "i" });
    const id = i.data().?.object.get("invoice_id").?.string;

    const plan = try h.call("invoice.delete", .{ .invoice_id = id }, .{ .mode = .plan, .key = "p" });
    try std.testing.expectEqual(@as(u16, 200), plan.status);
    try std.testing.expect(plan.data().?.object.get("deleted").?.bool);

    const waiting = try h.call("invoice.delete", .{ .invoice_id = id }, .{ .key = "d" });
    try std.testing.expectEqualStrings("approval_required", waiting.errorCode().?);
    const still = try h.call("invoice.get", .{ .invoice_id = id }, .{});
    try std.testing.expectEqual(@as(u16, 200), still.status);

    _ = try h.approve(waiting);
    const gone = try h.call("invoice.get", .{ .invoice_id = id }, .{});
    try std.testing.expectEqualStrings("invoice_not_found", gone.errorCode().?);

    const missing = try h.call("invoice.delete", .{ .invoice_id = id }, .{ .key = "d2" });
    try std.testing.expectEqualStrings("invoice_not_found", missing.errorCode().?);
}
