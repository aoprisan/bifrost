//! The app's operations, one file each under ops/. `bifrost new op` adds entries here.

pub const all = .{
    @import("ops/customer_create.zig"),
    @import("ops/customer_search.zig"),
    @import("ops/invoice_create.zig"),
    @import("ops/invoice_get.zig"),
    @import("ops/invoice_list.zig"),
    @import("ops/invoice_issue.zig"),
    @import("ops/invoice_totals.zig"),
    @import("ops/invoice_delete.zig"),
    @import("ops/invoice_export.zig"),
    @import("ops/invoice_send.zig"),
    // bifrost: new ops go above this line
};

test {
    @import("std").testing.refAllDecls(@This());
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}

// Traces recorded from a running server (`GET /_agent/trace/{id}`) must replay to the
// same decision: a change that alters a recorded outcome fails here.
test "recorded traces replay to the same decision" {
    const bf = @import("bifrost");
    const std = @import("std");
    inline for (.{ "customer_search", "invoice_create", "invoice_create_currency_mismatch" }) |name| {
        var h = try bf.testing.Harness(all).init(std.testing.allocator);
        defer h.deinit();
        try h.replayTrace(@embedFile("fixtures/traces/" ++ name ++ ".json"));
    }
}

// The REST routes (`.http` in the op files): plain HTTP for clients that are not agents.
test "REST routes: create, read, list, conflicts and the delete gate" {
    const bf = @import("bifrost");
    const std = @import("std");
    var h = try bf.testing.Harness(all).init(std.testing.allocator);
    defer h.deinit();

    const cus = try h.request(.POST, "/customers", .{ .body = "{\"name\":\"Acme SRL\",\"currency\":\"EUR\",\"vat_code\":\"RO1\"}", .key = "c1" });
    try std.testing.expectEqual(@as(u16, 201), cus.status);
    const cus_id = (try cus.json()).?.object.get("customer_id").?.string;
    const dup = try h.request(.POST, "/customers", .{ .body = "{\"name\":\"Other\",\"currency\":\"EUR\",\"vat_code\":\"RO1\"}", .key = "c2" });
    try std.testing.expectEqual(@as(u16, 409), dup.status);
    try std.testing.expectEqualStrings("duplicate_vat_code", (try dup.errorCode()).?);

    const body = try std.fmt.allocPrint(h.arena(), "{{\"customer_id\":\"{s}\",\"lines\":[{{\"description\":\"Audit\",\"amount_cents\":9900}}]}}", .{cus_id});
    const inv = try h.request(.POST, "/invoices", .{ .body = body, .key = "i1" });
    try std.testing.expectEqual(@as(u16, 201), inv.status);
    const inv_id = (try inv.json()).?.object.get("invoice_id").?.string;
    const location = inv.header("Location").?;
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(h.arena(), "/invoices/{s}", .{inv_id}), location);

    const got = try h.request(.GET, location, .{});
    try std.testing.expectEqual(@as(u16, 200), got.status);
    try std.testing.expectEqual(@as(i64, 9900), (try got.json()).?.object.get("total_cents").?.integer);
    try std.testing.expectEqual(@as(u16, 404), (try h.request(.GET, "/invoices/inv_nope", .{})).status);

    const page = try h.request(.GET, try std.fmt.allocPrint(h.arena(), "/invoices?customer_id={s}&limit=1", .{cus_id}), .{});
    try std.testing.expectEqual(@as(u16, 200), page.status);
    try std.testing.expectEqual(@as(usize, 1), (try page.json()).?.object.get("items").?.array.items.len);
    const bad = try h.request(.GET, "/invoices?limit=lots", .{});
    try std.testing.expectEqual(@as(u16, 400), bad.status);

    // invoice.delete is irreversible: 202 and the approval's URL in Location.
    const del = try h.request(.DELETE, location, .{ .key = "d1" });
    try std.testing.expectEqual(@as(u16, 202), del.status);
    try std.testing.expect(std.mem.startsWith(u8, del.header("Location").?, "/_agent/approvals/"));
    try std.testing.expectEqual(@as(u16, 405), (try h.request(.PUT, location, .{})).status);
}
