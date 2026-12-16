//! invoice.send

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");
const mail = @import("../mail.zig");

pub const Op = bf.op(.{
    .name = "invoice.send",
    .doc = "Email an issued invoice through the outside mail service; answers the message id. In plan mode nothing is sent and the id is a placeholder.",
    .effects = &.{.external},
    .idempotency = .key_required,
    .Input = struct {
        invoice_id: []const u8,
        to: []const u8,
        pub const constraints = .{ .to = .{ .min_len = 3, .max_len = 200 } };
    },
    .Output = struct { invoice_id: []const u8, message_id: []const u8 },
    .Errors = error{ InvoiceNotFound, NotIssued },
    .next = .{
        .InvoiceNotFound = .{ .op = "invoice.list", .why = "list invoices to find the id" },
        .NotIssued = .{ .op = "invoice.issue", .why = "only issued invoices can be sent; issue it first" },
    },
    .paths = .{ .InvoiceNotFound = "/invoice_id", .NotIssued = "/invoice_id" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const inv = (try ctx.read(m.Invoice, in.invoice_id)) orelse return error.InvoiceNotFound;
    if (inv.status != .issued) return error.NotIssued;
    const number = inv.number orelse inv.id;
    const sent = try ctx.external(mail.Service, .{
        .to = in.to,
        .subject = try std.fmt.allocPrint(ctx.arena, "Invoice {s}", .{number}),
        .body = try std.fmt.allocPrint(ctx.arena, "Invoice {s}: {d} cents ({s}).", .{ number, inv.total_cents, @tagName(inv.currency) }),
    });
    return .{ .invoice_id = inv.id, .message_id = sent.message_id };
}

test "invoice.send: not_issued for drafts; plan calls nothing; a call sends once" {
    var h = try bf.testing.Harness(@import("../ops.zig").all).init(std.testing.allocator);
    defer h.deinit();
    try h.stub(mail.Service, mail.stub);
    const c = try h.call("customer.create", .{ .name = "Acme", .currency = "EUR" }, .{ .key = "c" });
    const cid = c.data().?.object.get("customer_id").?.string;
    const i = try h.call("invoice.create", .{ .customer_id = cid, .lines = .{.{ .description = "x", .amount_cents = 1 }} }, .{ .key = "i" });
    const id = i.data().?.object.get("invoice_id").?.string;

    const draft = try h.call("invoice.send", .{ .invoice_id = id, .to = "a@example.com" }, .{ .key = "s0" });
    try std.testing.expectEqualStrings("not_issued", draft.errorCode().?);
    _ = try h.approve(try h.call("invoice.issue", .{ .invoice_id = id }, .{ .key = "iss" }));

    const plan = try h.call("invoice.send", .{ .invoice_id = id, .to = "a@example.com" }, .{ .mode = .plan, .key = "s1" });
    try std.testing.expectEqualStrings("msg_planned", plan.data().?.object.get("message_id").?.string);
    try std.testing.expectEqualStrings("external", plan.plan().?.get("effects").?.array.items[0].object.get("kind").?.string);
    try std.testing.expectEqual(@as(usize, 0), h.external_calls.items.len);

    const sent = try h.call("invoice.send", .{ .invoice_id = id, .to = "a@example.com" }, .{ .key = "s2" });
    try std.testing.expectEqualStrings("msg_stub", sent.data().?.object.get("message_id").?.string);
    const again = try h.call("invoice.send", .{ .invoice_id = id, .to = "a@example.com" }, .{ .key = "s2" });
    try std.testing.expect(again.replayed);
    try std.testing.expectEqual(@as(usize, 1), h.external_calls.items.len);
}

test "mail.fake: the same key gets the same msg_ id" {
    var a: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer a.deinit();
    const r: mail.Request = .{ .to = "a", .subject = "s", .body = "b" };
    const x = try mail.fake(std.testing.io, a.allocator(), "k1", r);
    try std.testing.expect(std.mem.startsWith(u8, x.message_id, "msg_"));
    try std.testing.expectEqualStrings(x.message_id, (try mail.fake(std.testing.io, a.allocator(), "k1", r)).message_id);
    try std.testing.expect(!std.mem.eql(u8, x.message_id, (try mail.fake(std.testing.io, a.allocator(), "k2", r)).message_id));
}
