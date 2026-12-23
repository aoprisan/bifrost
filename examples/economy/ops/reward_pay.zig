//! reward.pay

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "reward.pay",
    .doc = "Pay a player for something that happened in the game, once per `source`, the game's own name for it (`quest:42`): asked again, whatever the Idempotency-Key, it answers the first receipt with `duplicate` true and pays nothing. The game's server or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { rule: []const u8, trader_id: []const u8, source: []const u8 },
    .Output = struct { rule: []const u8, source: []const u8, trader_id: []const u8, account_id: []const u8, budget: []const u8, amount_cents: i64, tx_id: []const u8, balance_cents: i64, at_ms: i64, duplicate: bool },
    .Errors = error{ Forbidden, BadRequest, UnknownRewardRule, UnknownTrader, BudgetExhausted, BalanceCap },
    .paths = .{ .UnknownRewardRule = "/rule", .UnknownTrader = "/trader_id", .BadRequest = "/source" },
    .http = .{ .method = .POST, .path = "/api/v1/economy/rewards", .idempotency = .optional, .errors = .{ .Forbidden = 403, .BadRequest = 400, .UnknownRewardRule = 404, .UnknownTrader = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyGame(ctx);
    const source = m.clean(in.source, 128) orelse return ctx.fail(error.BadRequest, "a source is 1 to 128 characters");
    if (try ctx.read(m.Reward, source)) |paid| return out(paid, true);
    var rule = (try ctx.read(m.RewardRule, in.rule)) orelse return error.UnknownRewardRule;
    if (try ctx.read(m.Player, in.trader_id) == null) return error.UnknownTrader;
    var budget = (try ctx.read(m.Budget, rule.budget)) orelse return error.StoreFailed;
    const paid = m.pay(ctx, .{ .from = budget.id, .to = in.trader_id, .cents = rule.amount_cents, .out = .reward, .in = .reward, .memo = try m.print(ctx, "reward {s}: {s}", .{ rule.id, source }) }) catch |err| return switch (err) {
        error.InsufficientFunds => error.BudgetExhausted,
        else => |e| e,
    };
    budget.paid_cents += rule.amount_cents;
    budget.paid_count += 1;
    try m.save(ctx, m.Budget, budget);
    rule.paid_cents += rule.amount_cents;
    rule.paid_count += 1;
    try m.save(ctx, m.RewardRule, rule);
    const reward: m.Reward = .{ .id = source, .rule = rule.id, .trader_id = in.trader_id, .budget = budget.id, .amount_cents = rule.amount_cents, .tx_id = paid.tx_id, .balance_cents = paid.received.balance_cents, .at_ms = m.nowMs(ctx) };
    try m.add(ctx, m.Reward, source, reward);
    try m.tell(ctx, "reward_paid", out(reward, false));
    return out(reward, false);
}

fn out(r: m.Reward, duplicate: bool) Op.Output {
    return .{ .rule = r.rule, .source = r.id, .trader_id = r.trader_id, .account_id = r.trader_id, .budget = r.budget, .amount_cents = r.amount_cents, .tx_id = r.tx_id, .balance_cents = r.balance_cents, .at_ms = r.at_ms, .duplicate = duplicate };
}
