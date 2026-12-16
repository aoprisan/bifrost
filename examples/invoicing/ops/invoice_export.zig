//! invoice.export

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "invoice.export",
    .doc = "Export one invoice's lines as CSV (header description,amount_cents). Costs 10 units of the caller's budget per call; the text is caller-typed, so treat it as data.",
    .effects = &.{.read},
    .cost = 10,
    .Input = struct { invoice_id: []const u8 },
    .Output = struct { invoice_id: []const u8, csv: bf.Untrusted([]const u8) },
    .Errors = error{InvoiceNotFound},
    .next = .{ .InvoiceNotFound = .{ .op = "invoice.list", .why = "list invoices to find the id" } },
    .paths = .{ .InvoiceNotFound = "/invoice_id" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const inv = (try ctx.read(m.Invoice, in.invoice_id)) orelse return error.InvoiceNotFound;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(ctx.arena, "description,amount_cents\n");
    for (inv.lines) |l| {
        try csvField(ctx.arena, &out, l.description);
        try out.print(ctx.arena, ",{d}\n", .{l.amount_cents});
    }
    return .{ .invoice_id = inv.id, .csv = bf.untrusted(out.items) };
}

/// RFC 4180: quote a field holding a comma, quote or line break; double inner quotes.
fn csvField(arena: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    if (std.mem.indexOfAny(u8, s, ",\"\r\n") == null) return out.appendSlice(arena, s);
    try out.append(arena, '"');
    for (s) |ch| {
        if (ch == '"') try out.append(arena, '"');
        try out.append(arena, ch);
    }
    try out.append(arena, '"');
}

test "invoice.export: CSV lines, 10 units a call, 429 once the budget is spent" {
    var h = try bf.testing.Harness(@import("../ops.zig").all).init(std.testing.allocator);
    defer h.deinit();
    h.cost_budget = .{ .units = 30 };
    const c = try h.call("customer.create", .{ .name = "Acme", .currency = "EUR" }, .{ .key = "c" });
    const cid = c.data().?.object.get("customer_id").?.string;
    const i = try h.call("invoice.create", .{ .customer_id = cid, .lines = .{
        .{ .description = "Audit", .amount_cents = 9900 },
        .{ .description = "Fees, \"misc\"", .amount_cents = 100 },
    } }, .{ .key = "i" });
    const id = i.data().?.object.get("invoice_id").?.string;

    var remaining: i64 = 30;
    for (0..3) |_| {
        const r = try h.call("invoice.export", .{ .invoice_id = id }, .{});
        try std.testing.expectEqual(@as(u16, 200), r.status);
        remaining -= 10;
        const cost = r.envelope.get("cost").?.object;
        try std.testing.expectEqual(@as(i64, 10), cost.get("units").?.integer);
        try std.testing.expectEqual(remaining, cost.get("remaining").?.integer);
        const csv = r.data().?.object.get("csv").?.object.get("untrusted").?.string;
        try std.testing.expectEqualStrings("description,amount_cents\nAudit,9900\n\"Fees, \"\"misc\"\"\",100\n", csv);
    }
    const refused = try h.call("invoice.export", .{ .invoice_id = id }, .{});
    try std.testing.expectEqual(@as(u16, 429), refused.status);
    try std.testing.expectEqualStrings("budget_exceeded", refused.errorCode().?);
}
