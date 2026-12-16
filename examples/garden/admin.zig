//! Operator ops: run by `garden call NAME ...` on the server's database, never served.

pub const all = .{
    @import("admin/demo_load.zig"),
};

test {
    @import("std").testing.refAllDecls(@This());
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}
