//! world.reconcile

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

const supply = @import("supply_get.zig");

pub const Op = bf.op(.{
    .name = "world.reconcile",
    .doc = "Check the books from the records: the money adds up, nobody owes, the last entry of every wallet is its balance, and every unit of a good that was issued and not consumed is held by someone. Reads everything. Operator only.",
    .effects = &.{.read},
    .auth = .required,
    .trace = .errors,
    .Input = struct {},
    .Output = struct { valid: bool, wallets_checked: i64, players_checked: i64, goods_checked: i64, jobs_running: i64, budgets_checked: i64, minted_cents: i64, burned_cents: i64, outstanding_cents: i64, circulating_cents: i64, issues: []const []const u8 },
    .Errors = error{Forbidden},
    .http = .{ .method = .GET, .path = "/api/v1/economy/reconcile", .errors = .{ .Forbidden = 403 } },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    var issues: std.ArrayList([]const u8) = .empty;
    const s = try supply.count(ctx);
    if (!s.balanced) try issues.append(ctx.arena, try m.print(ctx, "wallets hold {d} cents, {d} are outstanding", .{ s.circulating_cents, s.outstanding_cents }));

    var players: i64 = 0;
    var after: ?[]const u8 = null;
    while (true) {
        const page = try ctx.listAfter(m.Wallet, after, 1000);
        for (page) |w| {
            if (w.kind == .player) players += 1;
            if (w.balance_cents < 0) try issues.append(ctx.arena, try m.print(ctx, "{s} owes {d} cents", .{ w.id, -w.balance_cents }));
            const last = try ctx.query(m.Entry, .{ .where = .{ .wallet = w.id }, .order_by = .n, .desc = true, .limit = 1 });
            const n, const balance = if (last.items.len == 1) .{ last.items[0].n, last.items[0].balance_cents } else .{ 0, 0 };
            if (n != w.entries or balance != w.balance_cents) try issues.append(ctx.arena, try m.print(ctx, "{s} differs from its last entry", .{w.id}));
        }
        if (page.len < 1000) break;
        after = page[page.len - 1].id;
    }

    var held: std.StringHashMapUnmanaged(i64) = .empty;
    after = null;
    while (true) {
        const page = try ctx.listAfter(m.Holding, after, 1000);
        for (page) |h| {
            if (h.qty < 1 or h.cost_cents < 0) try issues.append(ctx.arena, try m.print(ctx, "{s} is not a holding", .{h.id}));
            const sum = try held.getOrPutValue(ctx.arena, h.symbol, 0);
            sum.value_ptr.* += h.qty;
        }
        if (page.len < 1000) break;
        after = page[page.len - 1].id;
    }
    const goods = try ctx.list(m.Good, 1000);
    for (goods) |g| if ((held.get(g.id) orelse 0) != g.issued - g.consumed)
        try issues.append(ctx.arena, try m.print(ctx, "{s}: {d} held, {d} outstanding", .{ g.id, held.get(g.id) orelse 0, g.issued - g.consumed }));

    const running = try ctx.query(m.Job, .{ .where = .{ .status = .running }, .limit = m.max_running });
    return .{
        .valid = issues.items.len == 0,
        .wallets_checked = s.wallets,
        .players_checked = players,
        .goods_checked = @intCast(goods.len),
        .jobs_running = @intCast(running.items.len),
        .budgets_checked = @intCast((try ctx.list(m.Budget, 1000)).len),
        .minted_cents = s.minted_cents,
        .burned_cents = s.burned_cents,
        .outstanding_cents = s.outstanding_cents,
        .circulating_cents = s.circulating_cents,
        .issues = issues.items,
    };
}
