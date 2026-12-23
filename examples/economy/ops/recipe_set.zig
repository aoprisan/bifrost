//! recipe.set

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "recipe.set",
    .doc = "Write down how one thing is made of others: what goes in, what comes out, the cost, how long it takes, and what of the cost a cancelled job gets back (in hundredths of a percent). Writing it again changes only jobs started after. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8, inputs: []const m.Line = &.{}, outputs: []const m.Line, cost_cents: i64 = 0, duration_secs: i64, refund_bps: i64 = 0, note: ?[]const u8 = null },
    .Output = m.Recipe,
    .Errors = error{ Forbidden, BadRequest, UnknownSymbol, TooMany },
    .next = .{ .UnknownSymbol = .{ .op = "good.create", .why = "list the good first" } },
    .http = .{ .method = .POST, .path = "/api/v1/economy/admin/recipes", .idempotency = .optional, .errors = .{ .Forbidden = 403, .BadRequest = 400, .UnknownSymbol = 404, .TooMany = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const id = (try m.code(ctx.arena, in.id, 24)) orelse return ctx.fail(error.BadRequest, "a recipe id is 1 to 24 letters, digits, '-' and '_'");
    if (in.outputs.len == 0) return ctx.fail(error.BadRequest, "a recipe makes at least one thing");
    if (in.cost_cents < 0 or in.cost_cents > m.max_cents) return ctx.fail(error.BadRequest, "a recipe costs nothing or more");
    if (in.duration_secs < 0 or in.duration_secs > m.max_duration_secs) return ctx.fail(error.BadRequest, "a recipe takes at most 30 days");
    if (in.refund_bps < 0 or in.refund_bps > m.whole_bps) return ctx.fail(error.BadRequest, "a refund is at most the whole cost (10000 bps)");
    var recipe: m.Recipe = .{
        .id = id,
        .version = 1,
        .inputs = try lines(ctx, in.inputs),
        .outputs = try lines(ctx, in.outputs),
        .cost_cents = in.cost_cents,
        .duration_secs = in.duration_secs,
        .refund_bps = in.refund_bps,
        .note = m.clean(in.note, 140),
    };
    if (try ctx.read(m.Recipe, id)) |before| {
        recipe.version = before.version + 1;
        try m.save(ctx, m.Recipe, recipe);
    } else {
        if ((try ctx.list(m.Recipe, 256)).len == 256) return error.TooMany;
        try m.add(ctx, m.Recipe, id, recipe);
    }
    return recipe;
}

fn lines(ctx: *bf.Ctx, in: []const m.Line) (bf.FrameworkError || error{ BadRequest, UnknownSymbol })![]const m.Line {
    if (in.len > m.max_lines) return ctx.fail(error.BadRequest, "a recipe names at most 8 inputs and 8 outputs");
    const out = try ctx.arena.alloc(m.Line, in.len);
    for (in, out, 0..) |l, *o, i| {
        if (l.qty < 1 or l.qty > m.max_qty) return ctx.fail(error.BadRequest, "a recipe line is 1 to 1000000 units");
        const symbol = (try m.code(ctx.arena, l.symbol, 12)) orelse return error.UnknownSymbol;
        if (try ctx.read(m.Good, symbol) == null) return ctx.fail(error.UnknownSymbol, try m.print(ctx, "{s} is not listed", .{symbol}));
        for (out[0..i]) |before| if (m.is(before.symbol, symbol)) return ctx.fail(error.BadRequest, "name each good once on each side");
        o.* = .{ .symbol = symbol, .qty = l.qty };
    }
    return out;
}
