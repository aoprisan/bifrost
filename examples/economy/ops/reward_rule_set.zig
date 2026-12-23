//! reward_rule.set

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "reward_rule.set",
    .doc = "Say what a named reward is worth and which budget pays it. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8, budget: []const u8, amount_cents: i64, note: ?[]const u8 = null },
    .Output = m.RewardRule,
    .Errors = error{ Forbidden, BadRequest, UnknownBudget },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/rewards", .idempotency = .optional, .errors = .{ .Forbidden = 403, .BadRequest = 400, .UnknownBudget = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const id = m.clean(in.id, 64) orelse return ctx.fail(error.BadRequest, "a rule's id is 1 to 64 characters");
    if (!m.isAmount(in.amount_cents)) return ctx.fail(error.BadRequest, "a reward is one cent or more");
    if (try ctx.read(m.Budget, in.budget) == null) return error.UnknownBudget;
    var rule: m.RewardRule = .{ .id = id, .version = 1, .budget = in.budget, .amount_cents = in.amount_cents, .note = m.clean(in.note, 140) };
    if (try ctx.read(m.RewardRule, id)) |before| {
        rule.version = before.version + 1;
        rule.paid_cents = before.paid_cents;
        rule.paid_count = before.paid_count;
        try m.save(ctx, m.RewardRule, rule);
    } else try m.add(ctx, m.RewardRule, id, rule);
    return rule;
}
