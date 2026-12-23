//! job.start

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "job.start",
    .doc = "Make something by a recipe, `runs` times in one job. The inputs and the cost are taken now, the outputs arrive when it is due. It starts whole or not at all. The player or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { trader_id: []const u8, recipe: []const u8, runs: i64 = 1 },
    .Output = m.Job,
    .Errors = error{ Forbidden, UnknownTrader, UnknownRecipe, BadRequest, TooMany, InsufficientInventory, InsufficientFunds, BalanceCap },
    .next = .{ .UnknownRecipe = .{ .op = "recipe.list", .why = "see what can be made" }, .InsufficientInventory = .{ .op = "player.inventory", .why = "see what they hold" } },
    .paths = .{ .UnknownRecipe = "/recipe", .BadRequest = "/runs" },
    .http = .{ .method = .POST, .path = "/api/v1/economy/jobs", .status = 201, .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownTrader = 404, .UnknownRecipe = 404, .BadRequest = 400, .TooMany = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    _ = try m.actFor(ctx, in.trader_id, false);
    if (in.runs < 1 or in.runs > m.max_runs) return ctx.fail(error.BadRequest, "a job runs its recipe 1 to 1000 times");
    const id = (try m.code(ctx.arena, in.recipe, 24)) orelse return error.UnknownRecipe;
    const recipe = (try ctx.read(m.Recipe, id)) orelse return error.UnknownRecipe;
    const running = try ctx.query(m.Job, .{ .where = .{ .status = .running }, .order_by = .due_at_ms, .limit = m.max_running });
    if (running.items.len == m.max_running) return ctx.fail(error.TooMany, "the world runs as many jobs as it can");
    const cost = m.times(in.runs, recipe.cost_cents) orelse return ctx.fail(error.BadRequest, "that many runs cost more than a wallet holds");

    // Paid first: what is missing after that takes the payment back with it.
    const tx: ?[]const u8 = if (cost == 0) null else (try m.pay(ctx, .{
        .from = in.trader_id,
        .to = m.venue,
        .cents = cost,
        .out = .job_cost,
        .in = .job_cost,
        .memo = try m.print(ctx, "job: {s} x {d}", .{ id, in.runs }),
    })).tx_id;
    const inputs = try scaled(ctx, recipe.inputs, in.runs);
    for (inputs) |l| {
        const held = try m.held(ctx, in.trader_id, l.symbol);
        if (held < l.qty) return ctx.fail(error.InsufficientInventory, try m.print(ctx, "need {d} {s}, they hold {d}", .{ l.qty, l.symbol, held }));
    }
    var inputs_cost: i64 = 0;
    for (inputs) |l| {
        const good = (try ctx.read(m.Good, l.symbol)) orelse return error.StoreFailed;
        inputs_cost += (try m.take(ctx, good, in.trader_id, l.qty)).cost_cents;
    }
    const now = m.nowMs(ctx);
    var job: m.Job = .{
        .recipe = id,
        .recipe_version = recipe.version,
        .runs = in.runs,
        .trader_id = in.trader_id,
        .account_id = in.trader_id,
        .inputs = inputs,
        .outputs = try scaled(ctx, recipe.outputs, in.runs),
        .cost_cents = cost,
        .tx_id = tx,
        .inputs_cost_cents = inputs_cost,
        .started_at_ms = now,
        .due_at_ms = now + recipe.duration_secs * 1000,
        .refund_bps = recipe.refund_bps,
    };
    job.id = try ctx.insert(m.Job, job);
    return job;
}

/// At most 1,000 runs of 1,000,000 units: no overflow.
fn scaled(ctx: *bf.Ctx, lines: []const m.Line, runs: i64) error{OutOfMemory}![]const m.Line {
    const out = try ctx.arena.alloc(m.Line, lines.len);
    for (lines, out) |l, *o| o.* = .{ .symbol = l.symbol, .qty = l.qty * runs };
    return out;
}
