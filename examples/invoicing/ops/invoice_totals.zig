//! invoice.totals

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "invoice.totals",
    .doc = "Count a customer's invoices and sum their totals. Runs as a job: poll the job URL for the result.",
    .effects = &.{.read},
    .job = true,
    .Input = struct { customer_id: []const u8 },
    .Output = struct { customer_id: []const u8, invoices: u64, total_cents: u64 },
    .Errors = error{CustomerNotFound},
    .next = .{ .CustomerNotFound = .{ .op = "customer.search", .why = "find the id by name or VAT code" } },
    .paths = .{ .CustomerNotFound = "/customer_id" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    _ = (try ctx.read(m.Customer, in.customer_id)) orelse return error.CustomerNotFound;
    var invoices: u64 = 0;
    var total: u64 = 0;
    var cursor: ?[]const u8 = null;
    while (true) {
        const p = try m.page(ctx, m.Invoice, cursor, 200, struct {
            customer_id: []const u8,
            pub fn keep(f: @This(), i: m.Invoice) bool {
                return std.mem.eql(u8, f.customer_id, i.customer_id);
            }
        }{ .customer_id = in.customer_id });
        for (p.items) |i| {
            invoices += 1;
            total += i.total_cents;
        }
        // Callers polling the job see how many invoices were counted so far.
        ctx.progress(invoices, null, "invoices counted");
        cursor = p.next_cursor orelse break;
    }
    return .{ .customer_id = in.customer_id, .invoices = invoices, .total_cents = total };
}

test "invoice.totals runs as a job and sums the customer's invoices" {
    const ops = @import("../ops.zig");
    var h = try bf.testing.Harness(ops.all).init(std.testing.allocator);
    defer h.deinit();
    const cus = try h.call("customer.create", .{ .name = "Totals SRL", .currency = "EUR" }, .{ .key = "c" });
    const cus_id = cus.data().?.object.get("customer_id").?.string;
    _ = try h.call("invoice.create", .{ .customer_id = cus_id, .lines = .{.{ .description = "a", .amount_cents = 5000 }} }, .{ .key = "i1" });
    _ = try h.call("invoice.create", .{ .customer_id = cus_id, .lines = .{ .{ .description = "b", .amount_cents = 7000 }, .{ .description = "c", .amount_cents = 500 } } }, .{ .key = "i2" });

    const plan = try h.call("invoice.totals", .{ .customer_id = cus_id }, .{ .mode = .plan });
    try std.testing.expectEqual(@as(i64, 12500), plan.data().?.object.get("total_cents").?.integer);

    const started = try h.call("invoice.totals", .{ .customer_id = cus_id }, .{ .key = "t" });
    try std.testing.expectEqual(@as(u16, 202), started.status);
    try std.testing.expectEqualStrings("job_started", started.errorCode().?);
    try std.testing.expectEqual(@as(usize, 1), try h.runJobs());
    const job = (try h.job(started)).envelope;
    try std.testing.expectEqualStrings("succeeded", job.get("status").?.string);
    const data = job.get("response").?.object.get("data").?.object;
    try std.testing.expectEqual(@as(i64, 2), data.get("invoices").?.integer);
    try std.testing.expectEqual(@as(i64, 12500), data.get("total_cents").?.integer);

    const missing = try h.call("invoice.totals", .{ .customer_id = "cus_nope" }, .{});
    _ = try h.runJobs();
    const failed = (try h.job(missing)).envelope;
    try std.testing.expectEqualStrings("failed", failed.get("status").?.string);
    try std.testing.expectEqualStrings("customer_not_found", failed.get("response").?.object.get("error").?.object.get("code").?.string);
}
