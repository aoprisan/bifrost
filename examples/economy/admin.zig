//! Operator ops: run by `economy call NAME ...` on the server's database, never served.

pub const all = .{
    @import("admin/world_open.zig"),
};

test {
    @import("std").testing.refAllDecls(@This());
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}
