//! Records and rules of a game's economy: whole cents that only an operator creates or
//! destroys, goods that are made, held and used up, and work that finishes later.
//!
//! Money moves in one place, `pay`: what one wallet loses another gains. So the wallets
//! always hold what was minted less what was burned, and `supply.get` can check it.

const std = @import("std");
const bf = @import("bifrost");

/// The most a wallet holds, and the most one call moves.
pub const max_cents: i64 = 1_000_000_000_000_000;
pub const max_qty: i64 = 1_000_000;
pub const max_runs: i64 = 1_000;
pub const max_lines = 8;
pub const max_duration_secs: i64 = 30 * 24 * 3600;
/// Jobs that run at once, in the whole world.
pub const max_running = 1024;
pub const whole_bps: i64 = 10_000;
/// Facts kept for the game's server (`outbox.read`).
pub const outbox_cap: i64 = 10_000;

/// Who calls. Everybody else who has a credential is a player, by their id.
pub const operator = "operator";
/// The game's server: provisions players, pays rewards, moves goods for anyone.
pub const game = "game";

pub const treasury = "treasury";
pub const venue = "venue";

/// What was ever created and destroyed. Changes only with `account.deposit`,
/// `account.withdraw` and `world.open`.
pub const World = struct {
    pub const table = "world";
    id: []const u8 = "",
    minted_cents: i64,
    burned_cents: i64 = 0,
};
pub const the_world = "world";

pub const WalletKind = enum { treasury, venue, issuer, budget, player };

/// A player's wallet has the player's id, a good's issuer `issuer_{symbol}`.
pub const Wallet = struct {
    pub const table = "wallets";
    pub const id_prefix = "bud";
    id: []const u8 = "",
    kind: WalletKind,
    balance_cents: i64 = 0,
    /// Movements so far: the number of the last one.
    entries: i64 = 0,
};

/// One movement of money, as one wallet sees it.
pub const Entry = struct {
    pub const table = "entries";
    pub const id_prefix = "ent";
    pub const indexes = .{.{ .wallet, .n }};
    id: []const u8 = "",
    wallet: []const u8,
    n: i64,
    ts_ms: i64,
    kind: EntryKind,
    /// The same on both sides.
    tx_id: []const u8,
    amount_cents: i64,
    balance_cents: i64,
    symbol: ?[]const u8 = null,
    memo: ?[]const u8 = null,
};

pub const EntryKind = enum { deposit, withdrawal, transfer_in, transfer_out, purchase, job_cost, job_refund, reward, transfer };

/// A player as the game knows them (`external_id`), their account, their goods and
/// their wallet: all under one id.
pub const Player = struct {
    pub const table = "players";
    pub const id_prefix = "ply";
    pub const indexes = .{.{.external_id}};
    id: []const u8 = "",
    external_id: []const u8,
    name: ?bf.Untrusted([]const u8) = null,
    created_at_ms: i64,
};

/// Stored under its symbol. Every unit was issued by a purchase or a job, and is held by
/// a player until it is consumed: held = issued - consumed.
pub const Good = struct {
    pub const table = "goods";
    id: []const u8 = "",
    name: []const u8,
    unit: []const u8,
    issued: i64 = 0,
    consumed: i64 = 0,
};

/// What a player holds of one good, under `{player}/{symbol}`; deleted at zero.
pub const Holding = struct {
    pub const table = "holdings";
    pub const indexes = .{ .{ .player, .symbol }, .{.symbol} };
    id: []const u8 = "",
    player: []const u8,
    symbol: []const u8,
    qty: i64,
    /// What these units cost.
    cost_cents: i64,
};

/// A good the world sells, under its symbol. `available` null never runs out.
pub const CatalogItem = struct {
    pub const table = "catalog";
    id: []const u8 = "",
    price_cents: i64,
    available: ?i64 = null,
    issued: i64 = 0,
    note: ?[]const u8 = null,
};

pub const Line = struct { symbol: []const u8, qty: i64 };

/// Stored under its name in upper case. `version` counts how often it was written.
pub const Recipe = struct {
    pub const table = "recipes";
    id: []const u8 = "",
    version: i64,
    inputs: []const Line,
    outputs: []const Line,
    cost_cents: i64,
    duration_secs: i64,
    refund_bps: i64,
    note: ?[]const u8 = null,
};

pub const JobStatus = enum { running, done, cancelled };

/// A recipe at work. Its inputs and cost are gone, its outputs decided: writing the
/// recipe again changes the next job, not this one.
pub const Job = struct {
    pub const table = "jobs";
    pub const id_prefix = "job";
    pub const indexes = .{ .{ .status, .due_at_ms }, .{ .trader_id, .started_at_ms } };
    id: []const u8 = "",
    recipe: []const u8,
    recipe_version: i64,
    runs: i64,
    trader_id: []const u8,
    account_id: []const u8,
    inputs: []const Line,
    outputs: []const Line,
    cost_cents: i64,
    /// Null for a job that cost nothing.
    tx_id: ?[]const u8,
    /// What the inputs had cost: it goes into what the outputs cost.
    inputs_cost_cents: i64,
    started_at_ms: i64,
    due_at_ms: i64,
    finished_at_ms: ?i64 = null,
    status: JobStatus = .running,
    refund_bps: i64,
    refunded_cents: i64 = 0,
};

/// A pot that rewards are paid from, under its wallet's id.
pub const Budget = struct {
    pub const table = "budgets";
    id: []const u8 = "",
    name: []const u8,
    created_at_ms: i64,
    paid_cents: i64 = 0,
    paid_count: i64 = 0,
};

pub const RewardRule = struct {
    pub const table = "reward_rules";
    id: []const u8 = "",
    version: i64,
    budget: []const u8,
    amount_cents: i64,
    note: ?[]const u8 = null,
    paid_cents: i64 = 0,
    paid_count: i64 = 0,
};

/// A reward paid, under the game's own name for what earned it (`quest:42`).
pub const Reward = struct {
    pub const table = "rewards";
    id: []const u8 = "",
    rule: []const u8,
    trader_id: []const u8,
    budget: []const u8,
    amount_cents: i64,
    tx_id: []const u8,
    balance_cents: i64,
    at_ms: i64,
};

/// How far the outbox got: the last fact written, and the last the game has read.
pub const Outbox = struct {
    pub const table = "outbox";
    id: []const u8 = "",
    latest: i64 = 0,
    cursor: i64 = 0,
    /// Facts dropped before the game had read them.
    dropped: i64 = 0,
};
pub const the_outbox = "outbox";

/// A fact for the game, under its number in 16 digits, so ids sort as numbers do.
pub const Fact = struct {
    pub const table = "facts";
    id: []const u8 = "",
    seq: i64,
    kind: []const u8,
    at_ms: i64,
    event: bf.Json,
};

// --- money ------------------------------------------------------------------

pub const MoneyError = bf.FrameworkError || error{ InsufficientFunds, BalanceCap };

pub const Payment = struct {
    from: []const u8,
    to: []const u8,
    cents: i64,
    /// What each side writes down.
    out: EntryKind,
    in: EntryKind,
    symbol: ?[]const u8 = null,
    memo: ?[]const u8 = null,
};

pub const Paid = struct { tx_id: []const u8, sent: Entry, received: Entry };

/// Move money between two different wallets, whole or not at all.
pub fn pay(ctx: *bf.Ctx, p: Payment) MoneyError!Paid {
    var from = try wallet(ctx, p.from);
    var to = try wallet(ctx, p.to);
    if (from.balance_cents < p.cents)
        return ctx.fail(error.InsufficientFunds, try print(ctx, "need {d} cents, {s} has {d}", .{ p.cents, from.id, from.balance_cents }));
    if (p.cents > max_cents - to.balance_cents)
        return ctx.fail(error.BalanceCap, try print(ctx, "{s} would hold more than {d} cents", .{ to.id, max_cents }));
    from.balance_cents -= p.cents;
    to.balance_cents += p.cents;
    const tx = try txId(ctx);
    const sent = try write(ctx, &from, p.out, tx, -p.cents, p.symbol, p.memo);
    const received = try write(ctx, &to, p.in, tx, p.cents, p.symbol, p.memo);
    return .{ .tx_id = tx, .sent = sent, .received = received };
}

/// Create money in a wallet (`cents` > 0) or destroy some of it (< 0): the only way the
/// supply changes.
pub fn mint(ctx: *bf.Ctx, id: []const u8, cents: i64, memo: ?[]const u8) MoneyError!Entry {
    var w = try wallet(ctx, id);
    var world = (try ctx.read(World, the_world)) orelse return error.StoreFailed;
    if (cents < 0) {
        if (w.balance_cents < -cents)
            return ctx.fail(error.InsufficientFunds, try print(ctx, "need {d} cents, {s} has {d}", .{ -cents, w.id, w.balance_cents }));
        world.burned_cents += -cents;
    } else {
        // The whole supply fits a wallet, so no sum of wallets overflows.
        if (cents > max_cents - (world.minted_cents - world.burned_cents))
            return ctx.fail(error.BalanceCap, try print(ctx, "the world would hold more than {d} cents", .{max_cents}));
        world.minted_cents += cents;
    }
    try save(ctx, World, world);
    w.balance_cents += cents;
    return write(ctx, &w, if (cents < 0) .withdrawal else .deposit, try txId(ctx), cents, null, memo);
}

fn write(ctx: *bf.Ctx, w: *Wallet, kind: EntryKind, tx: []const u8, cents: i64, symbol: ?[]const u8, memo: ?[]const u8) bf.FrameworkError!Entry {
    w.entries += 1;
    try save(ctx, Wallet, w.*);
    var e: Entry = .{
        .wallet = w.id,
        .n = w.entries,
        .ts_ms = nowMs(ctx),
        .kind = kind,
        .tx_id = tx,
        .amount_cents = cents,
        .balance_cents = w.balance_cents,
        .symbol = symbol,
        .memo = memo,
    };
    e.id = try ctx.insert(Entry, e);
    return e;
}

/// A name for a payment, from the call's key like every id.
fn txId(ctx: *bf.Ctx) bf.FrameworkError![]const u8 {
    return print(ctx, "tx_{s}", .{try ctx.randomCode(16, "0123456789abcdef")});
}

/// A wallet that must exist.
pub fn wallet(ctx: *bf.Ctx, id: []const u8) bf.FrameworkError!Wallet {
    return (try ctx.read(Wallet, id)) orelse error.StoreFailed;
}

pub fn issuerOf(ctx: *bf.Ctx, symbol: []const u8) bf.FrameworkError![]const u8 {
    return print(ctx, "issuer_{s}", .{symbol});
}

pub fn isAmount(cents: i64) bool {
    return cents >= 1 and cents <= max_cents;
}

/// Units times a price, or null when no wallet could pay it.
pub fn times(qty: i64, cents: i64) ?i64 {
    const total = std.math.mul(i64, qty, cents) catch return null;
    return if (total > max_cents) null else total;
}

pub const WalletOut = struct {
    wallet: []const u8,
    kind: WalletKind,
    status: []const u8 = "active",
    balance_cents: i64,
    reserved_cents: i64 = 0,
    available_cents: i64,
    account_id: ?[]const u8,
};

pub fn walletOut(w: Wallet) WalletOut {
    return .{
        .wallet = w.id,
        .kind = w.kind,
        .balance_cents = w.balance_cents,
        .available_cents = w.balance_cents,
        .account_id = if (w.kind == .player) w.id else null,
    };
}

// --- goods ------------------------------------------------------------------

fn holdingId(ctx: *bf.Ctx, player: []const u8, symbol: []const u8) bf.FrameworkError![]const u8 {
    return print(ctx, "{s}/{s}", .{ player, symbol });
}

/// Units of `symbol` that `player` holds.
pub fn held(ctx: *bf.Ctx, player: []const u8, symbol: []const u8) bf.FrameworkError!i64 {
    return if (try ctx.read(Holding, try holdingId(ctx, player, symbol))) |h| h.qty else 0;
}

/// Issue units that did not exist to a player, who paid `cost_cents` for them. Returns
/// what they hold now.
pub fn issue(ctx: *bf.Ctx, good: Good, player: []const u8, qty: i64, cost_cents: i64) bf.FrameworkError!i64 {
    var g = good;
    g.issued += qty;
    try save(ctx, Good, g);
    const id = try holdingId(ctx, player, good.id);
    if (try ctx.read(Holding, id)) |before| {
        var h = before;
        h.qty += qty;
        h.cost_cents += cost_cents;
        try save(ctx, Holding, h);
        return h.qty;
    }
    try add(ctx, Holding, id, .{ .player = player, .symbol = good.id, .qty = qty, .cost_cents = cost_cents });
    return qty;
}

pub const Taken = struct { left: i64, cost_cents: i64 };

/// Destroy units a player holds (`held` says they do), with their share of what they
/// cost, rounded down; the last unit takes the rest.
pub fn take(ctx: *bf.Ctx, good: Good, player: []const u8, qty: i64) bf.FrameworkError!Taken {
    var g = good;
    g.consumed += qty;
    try save(ctx, Good, g);
    const id = try holdingId(ctx, player, good.id);
    var h = (try ctx.read(Holding, id)) orelse return error.StoreFailed;
    if (h.qty == qty) {
        ctx.delete(Holding, id) catch return error.StoreFailed;
        return .{ .left = 0, .cost_cents = h.cost_cents };
    }
    const cost: i64 = @intCast(@divFloor(@as(i128, h.cost_cents) * qty, h.qty));
    h.qty -= qty;
    h.cost_cents -= cost;
    try save(ctx, Holding, h);
    return .{ .left = h.qty, .cost_cents = cost };
}

/// End a job: its outputs come into being, at the cost of what went in.
pub fn deliver(ctx: *bf.Ctx, job: Job) bf.FrameworkError!void {
    var total: i64 = 0;
    for (job.outputs) |l| total += l.qty;
    const each = if (total == 0) 0 else @divFloor(job.cost_cents + job.inputs_cost_cents, total);
    for (job.outputs) |l| {
        // Goods are never taken off the list, so it is there.
        const good = (try ctx.read(Good, l.symbol)) orelse return error.StoreFailed;
        _ = try issue(ctx, good, job.trader_id, l.qty, each * l.qty);
    }
    var done = job;
    done.status = .done;
    done.finished_at_ms = nowMs(ctx);
    try save(ctx, Job, done);
    try tell(ctx, "job_done", .{ .job_id = job.id, .trader_id = job.trader_id, .recipe = job.recipe, .delivered = job.outputs, .at_ms = done.finished_at_ms.? });
}

// --- the outbox -------------------------------------------------------------

/// Write a fact for the game, in the call that makes it true, so neither exists without
/// the other.
pub fn tell(ctx: *bf.Ctx, comptime kind: []const u8, event: anytype) bf.FrameworkError!void {
    var box = (try ctx.read(Outbox, the_outbox)) orelse return error.StoreFailed;
    box.latest += 1;
    if (box.latest > outbox_cap) {
        const oldest = box.latest - outbox_cap;
        ctx.delete(Fact, try factId(ctx, oldest)) catch |err| switch (err) {
            error.NotFound => {},
            else => |e| return e,
        };
        if (oldest > box.cursor) box.dropped += 1;
    }
    try save(ctx, Outbox, box);
    try add(ctx, Fact, try factId(ctx, box.latest), .{
        .seq = box.latest,
        .kind = kind,
        .at_ms = nowMs(ctx),
        .event = bf.Json.parse(ctx.arena, try std.json.Stringify.valueAlloc(ctx.arena, event, .{})) catch return error.StoreFailed,
    });
}

pub fn factId(ctx: *bf.Ctx, seq: i64) bf.FrameworkError![]const u8 {
    return print(ctx, "{d:0>16}", .{@as(u64, @intCast(seq))});
}

// --- who may ----------------------------------------------------------------

pub const AccessError = bf.FrameworkError || error{ Forbidden, UnknownTrader };

/// Let the player themselves through, the operator, and the game's server if `and_game`;
/// then the player must exist.
pub fn actFor(ctx: *bf.Ctx, player: []const u8, and_game: bool) AccessError!Player {
    const who = ctx.caller().?;
    if (!is(who, player) and !is(who, operator) and !(and_game and is(who, game)))
        return ctx.fail(error.Forbidden, "that player is somebody else");
    return (try ctx.read(Player, player)) orelse ctx.fail(error.UnknownTrader, "no such player");
}

pub fn onlyOperator(ctx: *bf.Ctx) error{Forbidden}!void {
    if (!is(ctx.caller().?, operator)) return ctx.fail(error.Forbidden, "only the operator does this");
}

/// The game's server, or the operator.
pub fn onlyGame(ctx: *bf.Ctx) error{Forbidden}!void {
    if (!is(ctx.caller().?, operator) and !is(ctx.caller().?, game)) return ctx.fail(error.Forbidden, "only the game's server does this");
}

// --- small things -----------------------------------------------------------

pub fn is(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub fn print(ctx: *bf.Ctx, comptime fmt: []const u8, args: anytype) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(ctx.arena, fmt, args);
}

/// An update of a record this call has read.
pub fn save(ctx: *bf.Ctx, comptime T: type, value: T) bf.FrameworkError!void {
    ctx.update(T, value.id, value) catch |err| return switch (err) {
        error.NotFound => error.StoreFailed,
        else => |e| e,
    };
}

/// A record under an id this call knows to be free.
pub fn add(ctx: *bf.Ctx, comptime T: type, id: []const u8, value: T) bf.FrameworkError!void {
    ctx.insertAs(T, id, value) catch |err| return switch (err) {
        error.Conflict => error.StoreFailed,
        else => |e| e,
    };
}

pub fn nowMs(ctx: *const bf.Ctx) i64 {
    return @divTrunc(ctx.now(), std.time.ns_per_ms);
}

/// `text` trimmed, or null when nothing is left or it is longer than `max` bytes.
pub fn clean(text: ?[]const u8, max: usize) ?[]const u8 {
    const t = std.mem.trim(u8, text orelse return null, " \t\r\n");
    return if (t.len == 0 or t.len > max) null else t;
}

/// A symbol or a recipe's name in upper case: letters, digits, `-` and `_`, at most
/// `max`; or null.
pub fn code(arena: std.mem.Allocator, text: []const u8, max: usize) error{OutOfMemory}!?[]const u8 {
    const t = clean(text, max) orelse return null;
    for (t) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return null;
    return try std.ascii.allocUpperString(arena, t);
}

test "codes, text and products" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try std.testing.expectEqualStrings("IRON-ORE", (try code(a, " iron-ore ", 12)).?);
    for ([_][]const u8{ "", "a b", "é", "toolongbyfar1" }) |bad| try std.testing.expect(try code(a, bad, 12) == null);
    try std.testing.expect(clean("  ", 5) == null);
    try std.testing.expectEqual(@as(?i64, 600), times(3, 200));
    try std.testing.expectEqual(@as(?i64, null), times(max_qty, max_cents));
}
