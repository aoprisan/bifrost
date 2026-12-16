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
