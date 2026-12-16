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
    .http = .{ .method = .POST, .path = "/invoices/{invoice_id}/issue", .errors = .{ .InvoiceNotFound = 404, .AlreadyIssued = 409 } },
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

test "invoice.issue: waits for approval, runs once approved, then already_issued" {
    var h = try bf.testing.Harness(@import("../ops.zig").all).init(std.testing.allocator);
    defer h.deinit();
    const c = try h.call("customer.create", .{ .name = "Acme", .currency = "EUR" }, .{ .key = "c" });
    const cid = c.data().?.object.get("customer_id").?.string;
    const i = try h.call("invoice.create", .{ .customer_id = cid, .lines = .{.{ .description = "x", .amount_cents = 1 }} }, .{ .key = "i" });
    const id = i.data().?.object.get("invoice_id").?.string;

    // Irreversible: the first call waits for a human and changes nothing.
    const waiting = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "s1" });
    try std.testing.expectEqual(@as(u16, 202), waiting.status);
    try std.testing.expectEqualStrings("approval_required", waiting.errorCode().?);
    const before = try h.call("invoice.get", .{ .invoice_id = id }, .{});
    try std.testing.expectEqualStrings("draft", before.data().?.object.get("status").?.string);

    const doc = try h.approve(waiting);
    try std.testing.expectEqualStrings("approved", doc.envelope.get("status").?.string);
    const r = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "s1" });
    try std.testing.expect(r.replayed);
    try std.testing.expectEqualStrings("issued", r.data().?.object.get("status").?.string);

    // Errors need no approval: they come back at once.
    const again = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "s2" });
    try std.testing.expectEqualStrings("already_issued", again.errorCode().?);
    const missing = try h.call("invoice.issue", .{ .invoice_id = "inv_nope" }, .{ .key = "s3" });
    try std.testing.expectEqualStrings("invoice_not_found", missing.errorCode().?);
}

test "invoice.issue: approval document, reject, expiry and the commit path" {
    var h = try bf.testing.Harness(@import("../ops.zig").all).init(std.testing.allocator);
    defer h.deinit();
    const c = try h.call("customer.create", .{ .name = "Acme", .currency = "EUR" }, .{ .key = "c" });
    const cid = c.data().?.object.get("customer_id").?.string;
    const i = try h.call("invoice.create", .{ .customer_id = cid, .lines = .{.{ .description = "x", .amount_cents = 1 }} }, .{ .key = "i" });
    const id = i.data().?.object.get("invoice_id").?.string;

    // Pending: effects include the irreversible one, no decided_at, no response.
    const waiting = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "k1" });
    const url = waiting.envelope.get("approval").?.string;
    const doc = (try h.get(url)).envelope;
    try std.testing.expectEqualStrings("pending", doc.get("status").?.string);
    try std.testing.expectEqualStrings("irreversible", doc.get("effects").?.array.items[0].object.get("kind").?.string);
    try std.testing.expect(doc.get("decided_at") == null and doc.get("response") == null);
    try std.testing.expectEqualStrings(waiting.envelope.get("trace").?.string, doc.get("trace").?.string);
    // A retry with the same key points to the same approval.
    const retry = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "k1" });
    try std.testing.expectEqualStrings(url, retry.envelope.get("approval").?.string);

    // Rejected: decided_at and the reason as untrusted text; nothing was applied.
    const rejected = try h.decide(waiting, false, "wrong customer");
    try std.testing.expectEqualStrings("rejected", rejected.envelope.get("status").?.string);
    try std.testing.expect(rejected.envelope.get("decided_at") != null);
    try std.testing.expectEqualStrings("wrong customer", rejected.envelope.get("reason").?.object.get("untrusted").?.string);
    try std.testing.expectEqualStrings("draft", (try h.call("invoice.get", .{ .invoice_id = id }, .{})).data().?.object.get("status").?.string);
    try std.testing.expectError(error.ApprovalNotPending, h.decide(waiting, true, null));

    // Expired after a day without a decision.
    const later = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "k2" });
    h.advance(25 * std.time.ns_per_hour);
    try std.testing.expectEqualStrings("expired", (try h.get(later.envelope.get("approval").?.string)).envelope.get("status").?.string);

    // A committed plan also waits for approval.
    const plan = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .mode = .plan, .key = "k3" });
    const committed = try h.commit("invoice.issue", plan, "k3");
    try std.testing.expectEqual(@as(u16, 202), committed.status);
    _ = try h.approve(committed);
    const done = try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "k3" });
    try std.testing.expectEqualStrings("issued", done.data().?.object.get("status").?.string);

    try std.testing.expectEqual(@as(u16, 404), (try h.get("/_agent/approvals/ap_nope")).status);
}
