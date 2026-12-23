//! The economy over its HTTP routes, on the Harness. tests/economy.py runs the same
//! rules against a real server, and against fehu's and galdr's.

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const admin = @import("admin.zig");
const m = @import("model.zig");

const H = bf.testing.Harness(ops.all ++ admin.all);
const eq = std.testing.expectEqual;
const eqs = std.testing.expectEqualStrings;
const Object = std.json.ObjectMap;

const Player = struct { id: []const u8, key: []const u8 };

const World = struct {
    h: *H,
    operator: []const u8,
    game: []const u8,

    fn open(h: *H) !World {
        const r = (try h.call("world.open", .{ .treasury_cents = 1_000_000 }, .{ .key = "open" })).data().?.object;
        const w: World = .{ .h = h, .operator = r.get("operator_key").?.string, .game = r.get("game_key").?.string };
        for ([_][]const u8{ "ORE", "INGOT" }) |s| _ = try w.post(w.operator, "admin/goods", .{ .symbol = s }, 201);
        _ = try w.post(w.operator, "admin/catalog", .{ .symbol = "ORE", .price_cents = 100, .available = 50 }, 200);
        _ = try w.post(w.operator, "admin/recipes", .{
            .id = "smelt",
            .inputs = .{.{ .symbol = "ORE", .qty = 2 }},
            .outputs = .{.{ .symbol = "INGOT", .qty = 1 }},
            .cost_cents = 50,
            .duration_secs = 60,
            .refund_bps = 5000,
        }, 200);
        return w;
    }

    fn player(w: World, name: []const u8, cents: i64) !Player {
        const p = try w.post(w.game, "players", .{ .external_id = name, .name = name }, 200);
        const one: Player = .{ .id = p.get("trader_id").?.string, .key = p.get("api_key").?.string };
        if (cents > 0) _ = try w.post(w.operator, try w.at("admin/accounts/{s}/deposit", .{one.id}), .{ .amount_cents = cents }, 200);
        return one;
    }

    fn at(w: World, comptime fmt: []const u8, args: anytype) ![]const u8 {
        return std.fmt.allocPrint(w.h.arena(), fmt, args);
    }

    fn post(w: World, key: []const u8, path: []const u8, body: anytype, status: u16) !Object {
        // std.json writes `.{}` as `[]`.
        const text = if (@typeInfo(@TypeOf(body)).@"struct".is_tuple) "{}" else try std.json.Stringify.valueAlloc(w.h.arena(), body, .{});
        return w.send(.POST, key, path, text, status);
    }

    fn get(w: World, key: []const u8, path: []const u8) !Object {
        return w.send(.GET, key, path, "", 200);
    }

    fn send(w: World, method: bf.host.Request.Method, key: []const u8, path: []const u8, body: []const u8, status: u16) !Object {
        const r = try w.h.request(method, try w.at("/api/v1/economy/{s}", .{path}), .{ .token = key, .body = body });
        if (r.status != status) std.debug.print("{s} {s}: {d} {s}\n", .{ @tagName(method), path, r.status, r.body });
        try eq(status, r.status);
        return (try r.json()).?.object;
    }

    fn refused(w: World, key: []const u8, path: []const u8, body: anytype, status: u16, code: []const u8) !void {
        try eqs(code, (try w.post(key, path, body, status)).get("code").?.string);
    }

    fn audit(w: World) !void {
        const r = try w.get(w.operator, "reconcile");
        for (r.get("issues").?.array.items) |i| std.debug.print("issue: {s}\n", .{i.string});
        try std.testing.expect(r.get("valid").?.bool);
    }
};

fn int(o: Object, name: []const u8) i64 {
    return o.get(name).?.integer;
}

test "buy, make, use: units and money add up" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const w = try World.open(&h);
    const ada = try w.player("ada", 10_000);

    const bought = try w.post(ada.key, "purchases", .{ .trader_id = ada.id, .symbol = "ore", .qty = 7 }, 201);
    try eq(@as(i64, 700), int(bought, "total_cents"));
    try eq(@as(i64, 43), int(bought, "available"));
    try w.refused(ada.key, "purchases", .{ .trader_id = ada.id, .symbol = "ORE", .qty = 44 }, 422, "catalog_exhausted");
    try w.refused(ada.key, "purchases", .{ .trader_id = ada.id, .symbol = "INGOT", .qty = 1 }, 404, "not_in_catalog");
    try w.refused(ada.key, "purchases", .{ .trader_id = ada.id, .symbol = "ORE", .qty = 0 }, 400, "bad_request");

    const used = try w.post(ada.key, "consume", .{ .trader_id = ada.id, .symbol = "ORE", .qty = 1 }, 200);
    try eq(@as(i64, 6), int(used, "position_qty"));

    const job = try w.post(ada.key, "jobs", .{ .trader_id = ada.id, .recipe = "smelt", .runs = 2 }, 201);
    try eqs("running", job.get("status").?.string);
    try eq(@as(i64, 400), int(job, "inputs_cost_cents"));
    try w.refused(ada.key, "jobs", .{ .trader_id = ada.id, .recipe = "smelt", .runs = 2 }, 422, "insufficient_inventory");
    try w.audit();

    // Not before it is due, and then once.
    h.advance(59 * std.time.ns_per_s);
    try eq(@as(usize, 0), try h.runSchedules());
    h.advance(std.time.ns_per_s);
    try eq(@as(usize, 1), try h.runSchedules());
    h.advance(std.time.ns_per_s);
    try eq(@as(usize, 0), try h.runSchedules());
    const inv = (try w.get(ada.key, try w.at("players/{s}/inventory", .{ada.id}))).get("inventory").?.array.items;
    try eq(@as(usize, 2), inv.len);
    try eqs("INGOT", inv[0].object.get("symbol").?.string);
    try eq(@as(i64, 2), int(inv[0].object, "qty"));
    try eq(@as(i64, 500), int(inv[0].object, "cost_cents"));
    try w.refused(ada.key, try w.at("jobs/{s}/cancel", .{job.get("id").?.string}), .{}, 409, "job_finished");

    // A cancelled job loses its inputs and gets half its cost back.
    const second = try w.post(ada.key, "jobs", .{ .trader_id = ada.id, .recipe = "SMELT" }, 201);
    const cancelled = try w.post(ada.key, try w.at("jobs/{s}/cancel", .{second.get("id").?.string}), .{}, 200);
    try eq(@as(i64, 25), int(cancelled, "refunded_cents"));
    h.advance(120 * std.time.ns_per_s);
    try eq(@as(usize, 0), try h.runSchedules());
    try eq(@as(i64, 10_000 - 700 - 100 - 25), int(try w.get(ada.key, try w.at("wallets/{s}", .{ada.id})), "balance_cents"));
    try w.audit();
}

test "money: who may move it, and that it is neither made nor lost on the way" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const w = try World.open(&h);
    const ada = try w.player("ada", 1_000);
    const bob = try w.player("bob", 0);

    _ = try w.post(ada.key, "transfers", .{ .from_account_id = ada.id, .to_account_id = bob.id, .amount_cents = 400 }, 201);
    try w.refused(ada.key, "transfers", .{ .from_account_id = bob.id, .to_account_id = ada.id, .amount_cents = 1 }, 403, "forbidden");
    try w.refused(w.game, "transfers", .{ .from_account_id = bob.id, .to_account_id = ada.id, .amount_cents = 1 }, 403, "forbidden");
    try w.refused(ada.key, "transfers", .{ .from_account_id = ada.id, .to_account_id = bob.id, .amount_cents = 601 }, 422, "insufficient_funds");
    try w.refused(ada.key, "transfers", .{ .from_account_id = ada.id, .to_account_id = bob.id, .amount_cents = -5 }, 400, "invalid_amount");
    try w.refused(ada.key, "transfers", .{ .from_account_id = ada.id, .to_account_id = ada.id, .amount_cents = 5 }, 400, "same_account");
    try w.refused(ada.key, "transfers", .{ .from_account_id = ada.id, .to_account_id = m.treasury, .amount_cents = 5 }, 404, "unknown_account");
    try w.refused(w.game, try w.at("admin/accounts/{s}/deposit", .{ada.id}), .{ .amount_cents = 5 }, 403, "forbidden");
    _ = try w.send(.GET, ada.key, try w.at("wallets/{s}", .{bob.id}), "", 403);

    const log = try w.get(ada.key, try w.at("wallets/{s}/transactions?limit=1", .{ada.id}));
    const newest = log.get("entries").?.array.items[0].object;
    try eq(@as(i64, -400), int(newest, "amount_cents"));
    try eqs("transfer_out", newest.get("kind").?.string);

    _ = try w.post(w.operator, try w.at("admin/accounts/{s}/withdraw", .{ada.id}), .{ .amount_cents = 600 }, 200);
    const s = try w.get(w.operator, "supply");
    try eq(@as(i64, 1_001_000), int(s, "minted_cents"));
    try eq(@as(i64, 600), int(s, "burned_cents"));
    try eq(@as(i64, 400), int(s, "player_cents"));
    try std.testing.expect(s.get("balanced").?.bool);
    // The supply has a limit, so no sum of wallets can overflow.
    try w.refused(w.operator, try w.at("admin/accounts/{s}/deposit", .{ada.id}), .{ .amount_cents = m.max_cents }, 422, "balance_cap");
    try w.audit();
}

test "rewards: once per source, as long as the budget lasts" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const w = try World.open(&h);
    const ada = try w.player("ada", 0);
    const again = try w.post(w.game, "players", .{ .external_id = "ada" }, 200);
    try std.testing.expect(!again.get("created").?.bool and again.get("api_key").? == .null);
    try eqs(ada.id, again.get("trader_id").?.string);

    const budget = (try w.post(w.operator, "admin/budgets", .{ .name = "quests", .cash_cents = 500 }, 201)).get("wallet").?.string;
    _ = try w.post(w.operator, "admin/rewards", .{ .id = "daily", .budget = budget, .amount_cents = 300 }, 200);
    const first = try w.post(w.game, "rewards", .{ .rule = "daily", .trader_id = ada.id, .source = "q:1" }, 200);
    const twice = try w.post(w.game, "rewards", .{ .rule = "daily", .trader_id = ada.id, .source = "q:1" }, 200);
    try std.testing.expect(!first.get("duplicate").?.bool and twice.get("duplicate").?.bool);
    try eqs(first.get("tx_id").?.string, twice.get("tx_id").?.string);
    try w.refused(w.game, "rewards", .{ .rule = "daily", .trader_id = ada.id, .source = "q:2" }, 422, "budget_exhausted");
    try w.refused(ada.key, "rewards", .{ .rule = "daily", .trader_id = ada.id, .source = "q:3" }, 403, "forbidden");
    _ = try w.post(w.operator, try w.at("admin/budgets/{s}/fund", .{budget}), .{ .amount_cents = 100 }, 200);
    _ = try w.post(w.game, "rewards", .{ .rule = "daily", .trader_id = ada.id, .source = "q:2" }, 200);
    try eq(@as(i64, 600), int(try w.get(ada.key, try w.at("wallets/{s}", .{ada.id})), "balance_cents"));

    // What the goods brought in goes back to the treasury.
    _ = try w.post(ada.key, "purchases", .{ .trader_id = ada.id, .symbol = "ORE", .qty = 6 }, 201);
    try eq(@as(i64, 600), int(try w.post(w.operator, "admin/wallets/issuer_ORE/sweep", .{}, 200), "swept_cents"));
    try w.refused(w.operator, "admin/wallets/issuer_ORE/sweep", .{}, 400, "invalid_amount");
    try w.refused(w.operator, try w.at("admin/wallets/{s}/sweep", .{ada.id}), .{}, 422, "not_takings");
    try w.audit();
}

test "the outbox: every fact once, from a cursor" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const w = try World.open(&h);
    const ada = try w.player("ada", 5_000);
    const page = try w.get(w.game, "outbox");
    const events = page.get("events").?.array.items;
    try eq(@as(usize, 3), events.len); // two goods, one deposit
    for (events, 1..) |e, i| try eq(@as(i64, @intCast(i)), int(e.object, "seq"));
    try eqs("minted", events[2].object.get("kind").?.string);

    _ = try w.post(w.game, "outbox/ack", .{ .through = 3 }, 200);
    _ = try w.post(w.game, "outbox/ack", .{ .through = 1 }, 200); // never back
    try eq(@as(usize, 0), (try w.get(w.game, "outbox")).get("events").?.array.items.len);
    _ = try w.post(ada.key, "purchases", .{ .trader_id = ada.id, .symbol = "ORE", .qty = 2 }, 201);
    // A refused call leaves no fact.
    try w.refused(ada.key, "purchases", .{ .trader_id = ada.id, .symbol = "ORE", .qty = 9999 }, 422, "catalog_exhausted");
    const more = try w.get(w.game, "outbox");
    try eq(@as(usize, 1), more.get("events").?.array.items.len);
    try eq(@as(i64, 4), int(more, "next"));
    try eq(@as(i64, 700), int((try w.get(w.game, "outbox?after=3&limit=1")).get("events").?.array.items[0].object.get("event").?.object, "total_cents") + 500);
    _ = try w.send(.GET, ada.key, "outbox", "", 403);
}

test "new keys withdraw the old ones" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const w = try World.open(&h);
    const r = (try h.call("world.open", .{}, .{ .key = "again" })).data().?.object;
    try eq(@as(i64, 1_000_000), r.get("minted_cents").?.integer);
    _ = try w.send(.GET, w.operator, "reconcile", "", 401);
    _ = try w.get(r.get("operator_key").?.string, "reconcile");
}

test "any order of calls keeps the books" {
    var h = try H.init(std.testing.allocator);
    defer h.deinit();
    const w = try World.open(&h);
    var players: [4]Player = undefined;
    for (&players, 0..) |*p, i| p.* = try w.player(try w.at("p{d}", .{i}), 3_000);
    var prng: std.Random.DefaultPrng = .init(bf.testing.sim_seed);
    const r = prng.random();
    var jobs: std.ArrayList([]const u8) = .empty;
    for (0..400) |i| {
        const p = players[r.uintLessThan(usize, players.len)];
        const q = players[r.uintLessThan(usize, players.len)];
        const n = r.intRangeAtMost(i64, 0, 6);
        const path: []const u8, const body: []const u8 = switch (r.uintLessThan(u8, 6)) {
            0 => .{ "transfers", try w.at("{{\"from_account_id\":\"{s}\",\"to_account_id\":\"{s}\",\"amount_cents\":{d}}}", .{ p.id, q.id, n * 300 }) },
            1 => .{ "purchases", try w.at("{{\"trader_id\":\"{s}\",\"symbol\":\"ORE\",\"qty\":{d}}}", .{ p.id, n }) },
            2 => .{ "consume", try w.at("{{\"trader_id\":\"{s}\",\"symbol\":\"INGOT\",\"qty\":{d}}}", .{ p.id, n }) },
            3 => .{ "jobs", try w.at("{{\"trader_id\":\"{s}\",\"recipe\":\"SMELT\",\"runs\":{d}}}", .{ p.id, n }) },
            4 => .{ if (jobs.items.len == 0) "jobs/none/cancel" else try w.at("jobs/{s}/cancel", .{jobs.items[r.uintLessThan(usize, jobs.items.len)]}), "{}" },
            else => {
                h.advance(@as(i96, r.intRangeAtMost(i64, 1, 40)) * std.time.ns_per_s);
                _ = try h.runSchedules();
                continue;
            },
        };
        const res = try h.request(.POST, try w.at("/api/v1/economy/{s}", .{path}), .{ .token = p.key, .body = body, .key = try w.at("k{d}", .{i}) });
        if (res.status >= 500) {
            std.debug.print("{s} {s}: {s}\n", .{ path, body, res.body });
            return error.TestUnexpectedResult;
        }
        if (res.status == 201 and std.mem.eql(u8, path, "jobs")) try jobs.append(h.arena(), (try res.json()).?.object.get("id").?.string);
        if (i % 25 == 0) try w.audit();
    }
    try std.testing.expect(jobs.items.len > 0);
    try w.audit();
}
