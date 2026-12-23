//! The economy's operations, one file each under ops/.

pub const all = .{
    @import("ops/good_create.zig"),
    @import("ops/catalog_list.zig"),
    @import("ops/catalog_set.zig"),
    @import("ops/catalog_remove.zig"),
    @import("ops/player_provision.zig"),
    @import("ops/player_list.zig"),
    @import("ops/player_inventory.zig"),
    @import("ops/wallet_get.zig"),
    @import("ops/wallet_transactions.zig"),
    @import("ops/wallet_sweep.zig"),
    @import("ops/account_deposit.zig"),
    @import("ops/account_withdraw.zig"),
    @import("ops/transfer_create.zig"),
    @import("ops/purchase_create.zig"),
    @import("ops/goods_consume.zig"),
    @import("ops/recipe_list.zig"),
    @import("ops/recipe_set.zig"),
    @import("ops/recipe_remove.zig"),
    @import("ops/job_start.zig"),
    @import("ops/job_list.zig"),
    @import("ops/job_get.zig"),
    @import("ops/job_cancel.zig"),
    @import("ops/job_settle.zig"),
    @import("ops/budget_list.zig"),
    @import("ops/budget_create.zig"),
    @import("ops/budget_fund.zig"),
    @import("ops/reward_rule_set.zig"),
    @import("ops/reward_rule_remove.zig"),
    @import("ops/reward_pay.zig"),
    @import("ops/supply_get.zig"),
    @import("ops/world_reconcile.zig"),
    @import("ops/outbox_read.zig"),
    @import("ops/outbox_ack.zig"),
    // bifrost: new ops go above this line
};

test {
    @import("std").testing.refAllDecls(@This());
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}
