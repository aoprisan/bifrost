//! invoice.issue

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "invoice.issue",
    .doc = "Issue a draft invoice: it gets a number and can no longer change. Irreversible; needs human approval unless the server auto-approves.",
    .effects = &.{ .write, .irreversible },
    .idempotency = .key_required,
    .Input = struct { invoice_id: []const u8 },
    .Output = struct { invoice_id: []const u8, status: m.Status, number: []const u8 },
    .Errors = error{ InvoiceNotFound, AlreadyIssued },
    .next = .{
        .InvoiceNotFound = .{ .op = "invoice.list", .why = "list invoices to find the id" },
        .AlreadyIssued = .{ .op = "invoice.get", .why = "read the issued invoice and its number" },
    },
    .paths = .{ .InvoiceNotFound = "/invoice_id", .AlreadyIssued = "/invoice_id" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    var inv = (try ctx.read(m.Invoice, in.invoice_id)) orelse return error.InvoiceNotFound;
    if (inv.status == .issued) return error.AlreadyIssued;
    // The number is derived from the id, so it is unique and the same in plan and commit.
    const suffix = inv.id[std.mem.indexOfScalar(u8, inv.id, '_').? + 1 ..];
    const number = try std.fmt.allocPrint(ctx.arena, "INV-{s}", .{suffix});
    inv.status = .issued;
    inv.number = number;
    ctx.update(m.Invoice, inv.id, inv) catch |err| return switch (err) {
        error.NotFound => error.InvoiceNotFound,
        else => |e| e,
    };
    return .{ .invoice_id = inv.id, .status = .issued, .number = number };
}

test "invoice.issue: once, then already_issued" {
    var h = try bf.testing.Harness(@import("../ops.zig").all).init(std.testing.allocator);
    defer h.deinit();
    const c = try h.call("customer.create", .{ .name = "Acme", .currency = "EUR" }, .{ .key = "c" });
    const cid = c.data().?.object.get("customer_id").?.string;
    const i = try h.call("invoice.create", .{ .customer_id = cid, .lines = .{.{ .description = "x", .amount_cents = 1 }} }, .{ .key = "i" });
    const id = i.data().?.object.get("invoice_id").?.string;
    const r = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "s1" });
    try std.testing.expectEqualStrings("issued", r.data().?.object.get("status").?.string);
    const again = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "s2" });
    try std.testing.expectEqualStrings("already_issued", again.errorCode().?);
}
