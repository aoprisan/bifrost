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
pub const identify_per_day = 20;

pub const Gardener = struct {
    pub const table = "gardeners";
    id: []const u8 = "",
    name: []const u8,
    home: ?[]const u8 = null,
    /// ISO 3166 alpha-2, upper case: set once, never chosen by the player.
    country: ?[]const u8 = null,
    charm: i64 = 0,
};

/// An offer as stored: who bought it and what each side has applied stay here.
pub const Offer = struct {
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

/// Identifications used by one gardener on one UTC day (`<gardener>/<day>`).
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
    return clean(arena, name, max_name);
}

/// A home city as the device names it: trimmed, at most 64 characters.
pub fn cleanHome(arena: std.mem.Allocator, home: ?[]const u8) !?[]const u8 {
    return clean(arena, home orelse return null, 64);
}

fn clean(arena: std.mem.Allocator, text: []const u8, max: usize) !?[]const u8 {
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
}
