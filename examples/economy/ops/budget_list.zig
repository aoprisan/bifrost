//! budget.list

const bf = @import("bifrost");
const m = @import("../model.zig");

const create = @import("budget_create.zig");

pub const Op = bf.op(.{
    .name = "budget.list",
    .doc = "The budgets with what is left in them, and the rules that say what each reward is worth. The game's server or the operator.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct { budgets: []const create.BudgetOut, rules: []const m.RewardRule },
    .Errors = error{Forbidden},
    .http = .{ .method = .GET, .path = "/api/v1/economy/budgets", .errors = .{ .Forbidden = 403 } },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    try m.onlyGame(ctx);
    const all = try ctx.list(m.Budget, 1000);
    const budgets = try ctx.arena.alloc(create.BudgetOut, all.len);
    for (all, budgets) |b, *o| o.* = try create.out(ctx, b);
    return .{ .budgets = budgets, .rules = try ctx.list(m.RewardRule, 1000) };
}
