//! Records and rules of a shared garden: who belongs to it, its beds and when each was
//! watered, the seeds on its shelf and the notes on its board.

const std = @import("std");
const bf = @import("bifrost");

const hour_ms: i64 = 60 * 60 * 1000;
const day_ms: i64 = 24 * hour_ms;

/// How long an invitation can be used.
pub const invite_ms: i64 = 14 * day_ms;
/// A bed watered this recently is not watered again.
pub const just_watered_ms: i64 = 12 * hour_ms;
pub const max_members = 500;
pub const max_beds = 500;
pub const max_seeds = 2000;
/// Beds one member may hold at once.
pub const max_beds_held = 3;
/// Notes one member may have on the board at once.
pub const max_notices_each = 10;

/// The one garden a server holds, under `the_garden`.
pub const Garden = struct {
    pub const table = "garden";
    id: []const u8 = "",
    name: []const u8,
    opened_at: i64,
};
pub const the_garden = "garden";

pub const Member = struct {
    pub const table = "members";
    pub const id_prefix = "mem";
    id: []const u8 = "",
    name: bf.Untrusted([]const u8),
    /// How the others can reach them, if they want to be reached.
    contact: ?bf.Untrusted([]const u8) = null,
    organiser: bool = false,
    joined_at: i64,
};

/// An invitation, stored under its code and deleted when it is used.
pub const Invite = struct {
    pub const table = "invites";
    id: []const u8 = "",
    organiser: bool = false,
    /// Set: signs this member in again (a new phone) instead of adding one.
    member: ?[]const u8 = null,
    expires_at: i64,
};

/// A bed, stored under its label (`A3`).
pub const Bed = struct {
    pub const table = "beds";
    pub const indexes = .{.{.holder}};
    id: []const u8 = "",
    holder: ?[]const u8 = null,
    water_every_days: i64,
    watered_at: ?i64 = null,
    watered_by: ?[]const u8 = null,
    planting: ?bf.Json = null,
    /// When it was added or last taken: its first watering is counted from here.
    since: i64,
};

pub const Seed = struct {
    pub const table = "seeds";
    pub const id_prefix = "seed";
    id: []const u8 = "",
    name: bf.Untrusted([]const u8),
    /// When to sow, as the packet says it ("March to May").
    sow: ?bf.Untrusted([]const u8) = null,
    packets: i64,
    given_by: []const u8,
    added_at: i64,
};

pub const Notice = struct {
    pub const table = "notices";
    pub const indexes = .{ .{.at}, .{.by} };
    pub const id_prefix = "note";
    id: []const u8 = "",
    text: bf.Untrusted([]const u8),
    by: []const u8,
    at: i64,
};

/// Someone named on a bed, a packet or a note.
pub const Person = struct { id: []const u8, name: ?bf.Untrusted([]const u8) };

/// The person with this id; no name when they have left the garden.
pub fn person(ctx: *bf.Ctx, id: []const u8) bf.FrameworkError!Person {
    const member = try ctx.read(Member, id);
    return .{ .id = id, .name = if (member) |m| m.name else null };
}

pub const BedOut = struct {
    id: []const u8,
    holder: ?Person,
    water_every_days: i64,
    watered_at: ?i64,
    watered_by: ?Person,
    /// Nobody watered it for `water_every_days`, and someone holds it.
    dry: bool,
    planting: ?bf.Json,
};

pub fn isDry(b: Bed, now: i64) bool {
    if (b.holder == null) return false;
    return now - (b.watered_at orelse b.since) >= b.water_every_days * day_ms;
}

pub fn bedOut(ctx: *bf.Ctx, b: Bed) bf.FrameworkError!BedOut {
    return .{
        .id = b.id,
        .holder = if (b.holder) |h| try person(ctx, h) else null,
        .water_every_days = b.water_every_days,
        .watered_at = b.watered_at,
        .watered_by = if (b.watered_by) |w| try person(ctx, w) else null,
        .dry = isDry(b, nowMs(ctx)),
        .planting = b.planting,
    };
}

pub const SeedOut = struct {
    id: []const u8,
    name: bf.Untrusted([]const u8),
    sow: ?bf.Untrusted([]const u8),
    packets: i64,
    given_by: Person,
};

pub fn seedOut(ctx: *bf.Ctx, s: Seed) bf.FrameworkError!SeedOut {
    return .{ .id = s.id, .name = s.name, .sow = s.sow, .packets = s.packets, .given_by = try person(ctx, s.given_by) };
}

/// The caller. Their credential is revoked in the call that removes them, so one always
/// has a record.
pub fn me(ctx: *bf.Ctx) bf.FrameworkError!Member {
    return (try ctx.read(Member, ctx.caller().?)) orelse error.StoreFailed;
}

/// An update of a record this call has read.
pub fn save(ctx: *bf.Ctx, comptime T: type, value: T) bf.FrameworkError!void {
    ctx.update(T, value.id, value) catch |err| return switch (err) {
        error.NotFound => error.StoreFailed,
        else => |e| e,
    };
}

/// A deletion of a record this call has read.
pub fn drop(ctx: *bf.Ctx, comptime T: type, id: []const u8) bf.FrameworkError!void {
    ctx.delete(T, id) catch |err| return switch (err) {
        error.NotFound => error.StoreFailed,
        else => |e| e,
    };
}

/// A new invitation: ten letters and digits a person can read out.
pub fn newInvite(ctx: *bf.Ctx, organiser: bool, member: ?[]const u8) bf.FrameworkError!Invite {
    const code = try ctx.randomCode(10, "ABCDEFGHJKLMNPQRSTUVWXYZ23456789");
    const invite: Invite = .{ .id = code, .organiser = organiser, .member = member, .expires_at = nowMs(ctx) + invite_ms };
    ctx.insertAs(Invite, code, invite) catch |err| return switch (err) {
        error.Conflict => error.StoreFailed,
        else => |e| e,
    };
    return invite;
}

/// Milliseconds since the epoch, as browsers count.
pub fn nowMs(ctx: *const bf.Ctx) i64 {
    return @divTrunc(ctx.now(), std.time.ns_per_ms);
}

/// `text` trimmed, without control characters other than line breaks; null when nothing
/// is left, when it is longer than `max` characters, or when it is not UTF-8.
pub fn clean(arena: std.mem.Allocator, text: []const u8, max: usize) error{OutOfMemory}!?[]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    var it = (std.unicode.Utf8View.init(std.mem.trim(u8, text, " \t\r\n")) catch return null).iterator();
    while (it.nextCodepointSlice()) |cp| {
        if (cp.len == 1 and std.ascii.isControl(cp[0]) and cp[0] != '\n') continue;
        if (n == max) return null;
        try out.appendSlice(arena, cp);
        n += 1;
    }
    return if (out.items.len == 0) null else out.items;
}

/// A bed's label in upper case, or null: up to six letters, digits and dashes.
pub fn label(arena: std.mem.Allocator, text: []const u8) error{OutOfMemory}!?[]const u8 {
    const t = std.mem.trim(u8, text, " ");
    if (t.len == 0 or t.len > 6) return null;
    for (t) |c| if (!(std.ascii.isAlphanumeric(c) or c == '-')) return null;
    return try std.ascii.allocUpperString(arena, t);
}

/// Whether `v` is a planting: `{"rows": [["tomato", "", "basil"], ...]}`, at most 12 by
/// 12, each square a plant's name or "" when empty.
pub fn isPlanting(v: std.json.Value) bool {
    if (v != .object or v.object.count() != 1) return false;
    const rows = v.object.get("rows") orelse return false;
    if (rows != .array or rows.array.items.len == 0 or rows.array.items.len > 12) return false;
    for (rows.array.items) |row| {
        if (row != .array or row.array.items.len == 0 or row.array.items.len > 12) return false;
        for (row.array.items) |square| {
            if (square != .string or square.string.len > 40) return false;
        }
    }
    return true;
}

test "labels, text and plantings" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try std.testing.expectEqualStrings("A3", (try label(a, " a3 ")).?);
    for ([_][]const u8{ "", "too-long", "a/3", "é" }) |bad| try std.testing.expect(try label(a, bad) == null);
    try std.testing.expectEqualStrings("Ana\nB", (try clean(a, " Ana\x07\nB ", 5)).?);
    try std.testing.expect(try clean(a, "  ", 5) == null);
    try std.testing.expect(try clean(a, "sixsix", 5) == null);
    for ([_][]const u8{ "{\"rows\":[[\"tomato\",\"\"]]}", "{\"rows\":[[\"a\"],[\"b\",\"c\"]]}" }) |ok|
        try std.testing.expect(isPlanting((try bf.Json.parse(a, ok)).value));
    for ([_][]const u8{ "[]", "{}", "{\"rows\":[]}", "{\"rows\":[[1]]}", "{\"rows\":[[\"a\"]],\"more\":1}" }) |bad|
        try std.testing.expect(!isPlanting((try bf.Json.parse(a, bad)).value));
}
