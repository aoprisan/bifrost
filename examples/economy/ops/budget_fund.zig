//! budget.fund

const bf = @import("bifrost");
const m = @import("../model.zig");

const create = @import("budget_create.zig");

pub const Op = bf.op(.{
    .name = "budget.fund",
    .doc = "Put more of the treasury's money into a budget. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { wallet_id: []const u8, amount_cents: i64 },
    .Output = create.BudgetOut,
    .Errors = error{ Forbidden, UnknownBudget, InvalidAmount, InsufficientFunds, BalanceCap },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/budgets/{wallet_id}/fund", .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownBudget = 404, .InvalidAmount = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    if (!m.isAmount(in.amount_cents)) return ctx.fail(error.InvalidAmount, "an amount is one cent or more");
    const budget = (try ctx.read(m.Budget, in.wallet_id)) orelse return error.UnknownBudget;
    _ = try m.pay(ctx, .{ .from = m.treasury, .to = budget.id, .cents = in.amount_cents, .out = .transfer, .in = .transfer, .memo = try m.print(ctx, "budget: {s}", .{budget.name}) });
    return create.out(ctx, budget);
}
