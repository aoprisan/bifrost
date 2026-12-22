//! Records and rules shared by the garden server's ops: a port of the Garden game's
//! optional multiplayer server (aoprisan/garden `server/`, Rust and axum) to bifrost,
//! route for route, for the part that holds gardeners, the market, the inbox, the
//! gardens on show and plant identification (docs/garden-port.md).

const std = @import("std");
const bf = @import("bifrost");

/// Biggest offer: a parcel, not a warehouse.
pub const max_offer_seeds = 50;
pub const max_offer_petals = 5000;
/// Offers one gardener may have open at once.
pub const max_open_offers = 20;
/// How long an offer stays on the market before its seeds go home.
pub const offer_lifetime_ms: i64 = 14 * 24 * 60 * 60 * 1000;
pub const max_name = 24;
/// A hybrid's species row travels with its offer, as JSON.
pub const max_species_json = 4096;
/// The biggest garden kept for others to look at.
pub const max_garden_json = 1_500_000;
/// The biggest photograph /v1/identify takes.
pub const max_photo = 6 * 1024 * 1024;
/// Identifications per gardener per day.
pub const identify_per_gardener = 10;
/// Identifications one client address may have a day (fresh gardeners share it).
pub const identify_per_ip = 30;
/// Identifications the whole server may have a day (the key's quota).
pub const identify_per_day = 450;

/// Open swaps one gardener may have at once.
pub const max_open_swaps = 3;
/// Friends one gardener may have.
pub const max_friends = 5;
/// Gifts waiting at one friendship tree before more are held back.
pub const max_pending_gifts = 35;
/// Others' swaps I completed reported at once.
pub const max_taken_reported = 50;
/// Gifts bought a day, and presents waiting at one tree.
pub const max_purchases_a_day = 10;
pub const max_pending_presents = 50;
pub const day_ms: i64 = 24 * 60 * 60 * 1000;
/// Seen this recently counts as active in a country.
pub const active_ms: i64 = 30 * day_ms;

pub const Gardener = struct {
    pub const table = "gardeners";
    id: []const u8 = "",
    name: []const u8,
    home: ?[]const u8 = null,
    /// ISO 3166 alpha-2, upper case: set once, never chosen by the player.
    country: ?[]const u8 = null,
    charm: i64 = 0,
    created_at: i64 = 0,
    /// My one friend code, made the first time it is asked for.
    friend_code: ?[]const u8 = null,
    /// The last day (`2026-11-26`) of a first visit that gave gifts.
    checkin: ?[]const u8 = null,
    /// A demo garden: nobody signs in as it.
    demo: bool = false,
};

/// A gardener as the game reads one (`GET /v1/me`).
pub const Profile = struct { id: []const u8, name: []const u8, home: ?[]const u8, country: ?[]const u8, charm: i64 };

pub fn profile(g: Gardener) Profile {
    return .{ .id = g.id, .name = g.name, .home = g.home, .country = g.country, .charm = g.charm };
}

/// One seed put up for a swap, stored with who took it and what each side applied.
pub const Swap = struct {
    pub const indexes = .{ .{ .country, .state, .at }, .{.owner}, .{.taker} };
    pub const table = "swaps";
    pub const id_prefix = "swp";
    id: []const u8 = "",
    owner: []const u8,
    country: []const u8,
    seed: []const u8,
    species: ?bf.Json = null,
    want: ?[]const u8 = null,
    want_tier: ?i64 = null,
    seed_country: ?[]const u8 = null,
    at: i64,
    state: []const u8 = "open",
    taker: ?[]const u8 = null,
    taker_country: ?[]const u8 = null,
    taker_seed: ?[]const u8 = null,
    taker_species: ?bf.Json = null,
    taker_seed_country: ?[]const u8 = null,
    settled_at: ?i64 = null,
    owner_acked: bool = false,
    taker_acked: bool = false,
};

/// A swap as the game reads it.
pub const SwapOut = struct {
    id: []const u8,
    owner: []const u8,
    ownerName: []const u8,
    country: []const u8,
    seed: []const u8,
    species: ?bf.Json,
    want: ?[]const u8,
    wantTier: ?i64,
    seedCountry: ?[]const u8,
    at: i64,
    state: []const u8,
    takerName: ?[]const u8,
    takerCountry: ?[]const u8,
    takerSeed: ?[]const u8,
    takerSpecies: ?bf.Json,
    takerSeedCountry: ?[]const u8,
};

pub fn swapOut(ctx: *bf.Ctx, w: Swap) bf.FrameworkError!SwapOut {
    const owner = try ctx.read(Gardener, w.owner);
    const taker = if (w.taker) |t| try ctx.read(Gardener, t) else null;
    return .{
        .id = w.id,
        .owner = w.owner,
        .ownerName = if (owner) |o| o.name else "",
        .country = w.country,
        .seed = w.seed,
        .species = w.species,
        .want = w.want,
        .wantTier = w.want_tier,
        .seedCountry = w.seed_country,
        .at = w.at,
        .state = w.state,
        .takerName = if (taker) |t| t.name else null,
        .takerCountry = w.taker_country,
        .takerSeed = w.taker_seed,
        .takerSpecies = w.taker_species,
        .takerSeedCountry = w.taker_seed_country,
    };
}

/// A friend code, kept for good: a code once given always names its owner.
pub const FriendCode = struct {
    pub const table = "friend_codes";
    id: []const u8 = "",
    owner: []const u8,
};

/// Two gardeners linked as friends, under `a|b` (the ids in order).
pub const Friendship = struct {
    pub const table = "friendships";
    id: []const u8 = "",
    a: []const u8,
    b: []const u8,
    created_at: i64,
};

pub fn pairId(arena: std.mem.Allocator, x: []const u8, y: []const u8) ![]const u8 {
    const lo, const hi = if (std.mem.order(u8, x, y) == .lt) .{ x, y } else .{ y, x };
    return std.fmt.allocPrint(arena, "{s}|{s}", .{ lo, hi });
}

pub const Friend = struct { id: []const u8, name: []const u8, country: ?[]const u8, charm: i64, since: i64, garden: bool };

/// My friends, either way, oldest friendship first.
pub fn friendsOf(ctx: *bf.Ctx, me: []const u8) bf.FrameworkError![]Friend {
    var out: std.ArrayList(Friend) = .empty;
    for ([_][]const u8{ "a", "b" }) |side| {
        const links = if (side[0] == 'a') try ctx.find(Friendship, "a", me, 100) else try ctx.find(Friendship, "b", me, 100);
        for (links) |f| {
            const other = if (std.mem.eql(u8, f.a, me)) f.b else f.a;
            const g = (try ctx.read(Gardener, other)) orelse continue;
            try out.append(ctx.arena, .{ .id = g.id, .name = g.name, .country = g.country, .charm = g.charm, .since = f.created_at, .garden = (try ctx.read(Garden, g.id)) != null });
        }
    }
    std.mem.sort(Friend, out.items, {}, struct {
        fn lt(_: void, x: Friend, y: Friend) bool {
            return x.since < y.since or (x.since == y.since and std.mem.order(u8, x.id, y.id) == .lt);
        }
    }.lt);
    return out.items;
}

/// A friend's first visit of a day: a gift for the tree they feed.
pub const Gift = struct {
    pub const table = "gifts";
    pub const id_prefix = "gft";
    id: []const u8 = "",
    recipient: []const u8,
    giver: []const u8,
    day: []const u8,
    at: i64,
    acked: bool = false,
};

pub const GiftOut = struct { id: []const u8, from: []const u8, fromName: []const u8, day: []const u8, at: i64 };

pub const BasketBoost = struct { id: []const u8, count: i64 };
pub const Basket = struct { id: []const u8, name: []const u8, petals: i64 = 0, digs: i64 = 0, boosts: []const BasketBoost = &.{} };

/// A gift a friend bought me.
pub const Present = struct {
    pub const table = "presents";
    pub const id_prefix = "prs";
    id: []const u8 = "",
    recipient: []const u8,
    giver: []const u8,
    purchase: []const u8,
    basket: Basket,
    at: i64,
    acked: bool = false,
};

pub const PresentOut = struct { id: []const u8, from: []const u8, fromName: []const u8, basket: Basket, at: i64 };

/// A seed key's rarity: `basil` is 1, `basil~3` is 3.
pub fn seedTier(seed: []const u8) i64 {
    const i = std.mem.lastIndexOfScalar(u8, seed, '~') orelse return 1;
    return std.fmt.parseInt(i64, seed[i + 1 ..], 10) catch 1;
}

/// Days since 1970-01-01 of a civil date (Howard Hinnant's algorithm).
pub fn daysFromCivil(y0: i64, m: i64, d: i64) i64 {
    const y = if (m <= 2) y0 - 1 else y0;
    const era = @divFloor(y, 400);
    const yoe = y - era * 400;
    const mp = @mod(m + 9, 12);
    const doy = @divFloor(153 * mp + 2, 5) + d - 1;
    const doe = yoe * 365 + @divFloor(yoe, 4) - @divFloor(yoe, 100) + doy;
    return era * 146097 + doe - 719468;
}

/// The day number of `2026-11-27`, or null when it is not a real day so written.
pub fn dayNumber(day: []const u8) ?i64 {
    if (day.len != 10 or day[4] != '-' or day[7] != '-') return null;
    for (day, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return null;
    const y = std.fmt.parseInt(i64, day[0..4], 10) catch return null;
    const mo = std.fmt.parseInt(i64, day[5..7], 10) catch return null;
    const d = std.fmt.parseInt(i64, day[8..10], 10) catch return null;
    if (mo < 1 or mo > 12 or d < 1) return null;
    const n = daysFromCivil(y, mo, d);
    const next = if (mo == 12) daysFromCivil(y + 1, 1, 1) else daysFromCivil(y, mo + 1, 1);
    if (n >= next) return null;
    return n;
}

/// Day number `n` as `2026-11-27`.
pub fn dayText(arena: std.mem.Allocator, n: i64) ![]const u8 {
    const z = n + 719468;
    const era = @divFloor(z, 146097);
    const doe = z - era * 146097;
    const yoe = @divFloor(doe - @divFloor(doe, 1460) + @divFloor(doe, 36524) - @divFloor(doe, 146096), 365);
    const doy = doe - (365 * yoe + @divFloor(yoe, 4) - @divFloor(yoe, 100));
    const mp = @divFloor(5 * doy + 2, 153);
    const d = doy - @divFloor(153 * mp + 2, 5) + 1;
    const mo = if (mp < 10) mp + 3 else mp - 9;
    const y = yoe + era * 400 + @as(i64, if (mo <= 2) 1 else 0);
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}", .{ @as(u64, @intCast(y)), @as(u64, @intCast(mo)), @as(u64, @intCast(d)) });
}

/// A short id the device made (a purchase, a gift, a boost): letters, digits, `-`, `_`.
pub fn shortId(s: []const u8) ?[]const u8 {
    const t = std.mem.trim(u8, s, " ");
    if (t.len == 0 or t.len > 40) return null;
    for (t) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return null;
    return t;
}

/// A species row that may travel with a seed: a JSON object of at most
/// `max_species_json` bytes, or nothing.
pub fn speciesOk(ctx: *bf.Ctx, species: ?bf.Json) !bool {
    const sp = species orelse return true;
    return switch (sp.value) {
        .null => true,
        .object => (try std.json.Stringify.valueAlloc(ctx.arena, sp.value, .{})).len <= max_species_json,
        else => false,
    };
}

/// An offer as stored: who bought it and what each side has applied stay here.
pub const Offer = struct {
    pub const indexes = .{ .{ .state, .at }, .{.seller}, .{.buyer} };
    pub const table = "offers";
    pub const id_prefix = "off";
    id: []const u8 = "",
    seller: []const u8,
    seed: []const u8,
    count: i64,
    price: i64,
    species: ?bf.Json = null,
    at: i64,
    expires_at: i64,
    state: []const u8 = "open",
    buyer: ?[]const u8 = null,
    settled_at: ?i64 = null,
    seller_acked: bool = false,
    buyer_acked: bool = false,
};

/// An offer as the game reads it (camelCase, as the Rust server sends it).
pub const OfferOut = struct {
    id: []const u8,
    seller: []const u8,
    sellerName: []const u8,
    sellerHome: ?[]const u8,
    seed: []const u8,
    count: i64,
    price: i64,
    species: ?bf.Json,
    at: i64,
    expiresAt: i64,
    state: []const u8,
    buyerName: ?[]const u8,
};

/// A garden on show: the device's own picture of it, kept as it is.
pub const Garden = struct {
    pub const table = "gardens";
    id: []const u8 = "",
    body: bf.Json,
    updated_at: i64,
};

/// Identifications used on one UTC day by one gardener (`g:<gardener>/<day>`), one
/// address (`ip:<address>/<day>`) or the whole server (`all/<day>`).
pub const IdentifyUse = struct {
    pub const table = "identify_uses";
    id: []const u8 = "",
    count: i64,
};

/// Milliseconds since the epoch: the call's clock, as the Rust server counts.
pub fn nowMs(ctx: *const bf.Ctx) i64 {
    return @divTrunc(ctx.now(), std.time.ns_per_ms);
}

/// An offer's state now: an open offer past its time is expired.
pub fn stateOf(o: Offer, now_ms: i64) []const u8 {
    if (std.mem.eql(u8, o.state, "open") and o.expires_at < now_ms) return "expired";
    return o.state;
}

/// The offer as the game reads it, with the names of the people on it.
pub fn offerOut(ctx: *bf.Ctx, o: Offer, now_ms: i64) bf.FrameworkError!OfferOut {
    const seller = try ctx.read(Gardener, o.seller);
    const buyer = if (o.buyer) |b| try ctx.read(Gardener, b) else null;
    return .{
        .id = o.id,
        .seller = o.seller,
        .sellerName = if (seller) |s| s.name else "",
        .sellerHome = if (seller) |s| s.home else null,
        .seed = o.seed,
        .count = o.count,
        .price = o.price,
        .species = o.species,
        .at = o.at,
        .expiresAt = o.expires_at,
        .state = stateOf(o, now_ms),
        .buyerName = if (buyer) |b| b.name else null,
    };
}

/// A seed key as the game writes one: a species id (lower case, digits, `-` and `_`)
/// and an optional `~tier` from 2 to 9.
pub fn validSeed(seed: []const u8) bool {
    var kind = seed;
    if (std.mem.lastIndexOfScalar(u8, seed, '~')) |i| {
        kind = seed[0..i];
        const tier = seed[i + 1 ..];
        if (tier.len != 1 or tier[0] < '2' or tier[0] > '9') return false;
    }
    if (kind.len == 0 or kind.len > 64) return false;
    for (kind) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-' or c == '_')) return false;
    return true;
}

/// A gardener id the device made: letters, digits, `-` and `_`, not a demo's.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 64 or std.mem.startsWith(u8, id, "demo-")) return false;
    for (id) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-' or c == '_')) return false;
    return true;
}

/// A name trimmed, without control characters, at most `max_name` characters; null
/// when nothing is left.
pub fn cleanName(arena: std.mem.Allocator, name: []const u8) !?[]const u8 {
    return cleanText(arena, name, max_name);
}

/// A home city as the device names it: trimmed, at most 64 characters.
pub fn cleanHome(arena: std.mem.Allocator, home: ?[]const u8) !?[]const u8 {
    return cleanText(arena, home orelse return null, 64);
}

/// `text` trimmed, without control characters, at most `max` characters; null when
/// nothing is left.
pub fn cleanText(arena: std.mem.Allocator, text: []const u8, max: usize) !?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(std.mem.trim(u8, text, " \t\r\n")) catch return null).iterator();
    while (it.nextCodepointSlice()) |cp| {
        if (n == max) break;
        if (cp.len == 1 and std.ascii.isControl(cp[0])) continue;
        try out.appendSlice(arena, cp);
        n += 1;
    }
    const s = std.mem.trim(u8, out.items, " ");
    return if (s.len == 0) null else s;
}

/// An ISO 3166 alpha-2 code, upper-cased, or null (also for `XX` and `ZZ`).
pub fn cleanCountry(arena: std.mem.Allocator, c: ?[]const u8) !?[]const u8 {
    const t = std.mem.trim(u8, c orelse return null, " ");
    if (t.len != 2 or !std.ascii.isAlphabetic(t[0]) or !std.ascii.isAlphabetic(t[1])) return null;
    const up = try std.ascii.allocUpperString(arena, t);
    if (std.mem.eql(u8, up, "XX") or std.mem.eql(u8, up, "ZZ")) return null;
    return up;
}

test "seed keys, ids, names, countries" {
    try std.testing.expect(validSeed("basil"));
    try std.testing.expect(validSeed("basil~3"));
    try std.testing.expect(validSeed("x-basil-marigold~5"));
    try std.testing.expect(!validSeed(""));
    try std.testing.expect(!validSeed("Basil"));
    try std.testing.expect(!validSeed("basil~1"));
    try std.testing.expect(validId("gd-a_1"));
    try std.testing.expect(!validId("demo-kew"));
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try std.testing.expectEqualStrings("Ana", (try cleanName(a, "  Ana\x07 ")).?);
    try std.testing.expect((try cleanName(a, "  ")) == null);
    try std.testing.expectEqualStrings("RO", (try cleanCountry(a, "ro")).?);
    try std.testing.expect((try cleanCountry(a, "XX")) == null);
    try std.testing.expectEqual(@as(i64, 0), daysFromCivil(1970, 1, 1));
    try std.testing.expectEqualStrings("1969-12-31", try dayText(a, -1));
    try std.testing.expectEqualStrings("2026-11-27", try dayText(a, dayNumber("2026-11-27").?));
    for ([_][]const u8{ "2026-02-29", "2026-11-31", "2026-13-01", "2026-00-10", "2026-11-00", "2026-1-27", "2026/11/27" }) |bad|
        try std.testing.expect(dayNumber(bad) == null);
    try std.testing.expect(dayNumber("2024-02-29") != null);
    try std.testing.expectEqual(@as(i64, 3), seedTier("basil~3"));
}
