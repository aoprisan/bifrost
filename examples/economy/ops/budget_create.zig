//! budget.create

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "budget.create",
    .doc = "Set money of the treasury aside for rewards. When it is spent, no more rewards are paid from it. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { name: []const u8, cash_cents: i64 = 0 },
    .Output = BudgetOut,
    .Errors = error{ Forbidden, BadRequest, InvalidAmount, InsufficientFunds, BalanceCap },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/budgets", .status = 201, .idempotency = .optional, .errors = .{ .Forbidden = 403, .BadRequest = 400, .InvalidAmount = 400 } },
});

pub const BudgetOut = struct { wallet: []const u8, name: []const u8, created_at_ms: i64, balance_cents: i64, paid_cents: i64, paid_count: i64 };

pub fn out(ctx: *bf.Ctx, b: m.Budget) bf.FrameworkError!BudgetOut {
    return .{ .wallet = b.id, .name = b.name, .created_at_ms = b.created_at_ms, .balance_cents = (try m.wallet(ctx, b.id)).balance_cents, .paid_cents = b.paid_cents, .paid_count = b.paid_count };
}

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const name = m.clean(in.name, 64) orelse return ctx.fail(error.BadRequest, "name the budget in 1 to 64 characters");
    if (in.cash_cents < 0 or in.cash_cents > m.max_cents) return ctx.fail(error.InvalidAmount, "a budget is opened with nothing or more");
    const id = try ctx.insert(m.Wallet, .{ .kind = .budget });
    const budget: m.Budget = .{ .id = id, .name = name, .created_at_ms = m.nowMs(ctx) };
    try m.add(ctx, m.Budget, id, budget);
    if (in.cash_cents > 0) _ = try m.pay(ctx, .{ .from = m.treasury, .to = id, .cents = in.cash_cents, .out = .transfer, .in = .transfer, .memo = try m.print(ctx, "budget: {s}", .{name}) });
    return out(ctx, budget);
}
