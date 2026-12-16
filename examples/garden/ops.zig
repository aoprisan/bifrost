//! The garden server's operations, one file each under ops/.

pub const all = .{
    @import("ops/health.zig"),
    @import("ops/gardener_register.zig"),
    @import("ops/gardener_me.zig"),
    @import("ops/gardener_update.zig"),
    @import("ops/market_list.zig"),
    @import("ops/offer_post.zig"),
    @import("ops/offer_buy.zig"),
    @import("ops/offer_withdraw.zig"),
    @import("ops/inbox_get.zig"),
    @import("ops/inbox_ack.zig"),
    @import("ops/garden_put.zig"),
    @import("ops/garden_visit.zig"),
    @import("ops/plant_identify.zig"),
    @import("ops/countries_list.zig"),
    @import("ops/swaps_list.zig"),
    @import("ops/swaps_mine.zig"),
    @import("ops/swap_post.zig"),
    @import("ops/swap_cancel.zig"),
    @import("ops/swap_take.zig"),
    @import("ops/friends_get.zig"),
    @import("ops/friend_accept.zig"),
    @import("ops/friend_remove.zig"),
    @import("ops/gardens_best.zig"),
    @import("ops/checkin.zig"),
    @import("ops/gift_send.zig"),
    // bifrost: new ops go above this line
};

test {
    @import("std").testing.refAllDecls(@This());
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}
