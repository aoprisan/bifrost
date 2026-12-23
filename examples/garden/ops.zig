//! The shared garden's operations, one file each under ops/.

pub const all = .{
    @import("ops/health.zig"),
    @import("ops/member_join.zig"),
    @import("ops/member_me.zig"),
    @import("ops/member_update.zig"),
    @import("ops/member_list.zig"),
    @import("ops/member_remove.zig"),
    @import("ops/invite_create.zig"),
    @import("ops/bed_list.zig"),
    @import("ops/bed_add.zig"),
    @import("ops/bed_claim.zig"),
    @import("ops/bed_release.zig"),
    @import("ops/bed_plant.zig"),
    @import("ops/bed_water.zig"),
    @import("ops/seed_list.zig"),
    @import("ops/seed_give.zig"),
    @import("ops/seed_take.zig"),
    @import("ops/seed_import.zig"),
    @import("ops/notice_list.zig"),
    @import("ops/notice_post.zig"),
    @import("ops/notice_remove.zig"),
    // bifrost: new ops go above this line
};

test {
    @import("std").testing.refAllDecls(@This());
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}
