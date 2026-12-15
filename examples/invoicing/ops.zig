//! The app's operations, one file each under ops/. `bifrost new op` adds entries here.

pub const all = .{
    @import("ops/customer_create.zig"),
    @import("ops/customer_search.zig"),
    @import("ops/invoice_create.zig"),
    // bifrost: new ops go above this line
};

test {
    @import("std").testing.refAllDecls(@This());
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}
