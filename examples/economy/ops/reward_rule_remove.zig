//! reward_rule.remove

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "reward_rule.remove",
    .doc = "Stop paying a reward. What was paid stays paid. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.RewardRule,
    .Errors = error{ Forbidden, UnknownRewardRule },
    .http = .{ .method = .DELETE, .path = "/api/v1/economy/admin/rewards/{id}", .status = 200, .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownRewardRule = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const rule = (try ctx.read(m.RewardRule, in.id)) orelse return error.UnknownRewardRule;
    ctx.delete(m.RewardRule, in.id) catch return error.StoreFailed;
    return rule;
}
