//! demo.load: an operator's op, run by `garden call demo.load @demo-gardens.json`.

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Demo = struct {
    id: []const u8,
    name: []const u8,
    country: []const u8,
    charm: i64,
    picture: bf.Json,
};

pub const Op = bf.op(.{
    .name = "demo.load",
    .doc = "Load the demo gardens (the file `npm run demos` writes in the game's repo): each made again over itself as a gardener nobody signs in as, in its own country, with its charm and its picture on show; any demo garden the file no longer names is taken away. Ids start `demo-`.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { gardens: []const Demo },
    .Output = struct { loaded: usize, removed: usize },
    .Errors = error{Invalid},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const now = m.nowMs(ctx);
    for (in.gardens) |d| {
        const ok_id = std.mem.startsWith(u8, d.id, "demo-") and d.id.len <= 64 and for (d.id) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '-') break false;
        } else true;
        if (!ok_id) return ctx.fail(error.Invalid, try std.fmt.allocPrint(ctx.arena, "{s}: a demo garden's id starts demo-", .{d.id}));
        const country = (try m.cleanCountry(ctx.arena, d.country)) orelse
            return ctx.fail(error.Invalid, try std.fmt.allocPrint(ctx.arena, "{s}: no such country {s}", .{ d.id, d.country }));
        const name = (try m.cleanName(ctx.arena, d.name)) orelse
            return ctx.fail(error.Invalid, try std.fmt.allocPrint(ctx.arena, "{s}: a demo garden needs a name", .{d.id}));
        if (d.picture.value != .object) return ctx.fail(error.Invalid, try std.fmt.allocPrint(ctx.arena, "{s}: its picture is not a garden", .{d.id}));
        const before = try ctx.read(m.Gardener, d.id);
        const g: m.Gardener = .{
            .name = name,
            .country = country,
            .charm = std.math.clamp(d.charm, 0, 1_000_000_000),
            .created_at = if (before) |b| b.created_at else now,
            .demo = true,
        };
        try put(m.Gardener, ctx, d.id, g, before != null);
        // Nobody who ever held the id keeps it.
        try ctx.revokeCredentials(d.id);
        try put(m.Garden, ctx, d.id, .{ .body = d.picture, .updated_at = now }, try ctx.read(m.Garden, d.id) != null);
    }
    var removed: usize = 0;
    for (try ctx.find(m.Gardener, "demo", true, 100_000)) |g| {
        const kept = for (in.gardens) |d| {
            if (std.mem.eql(u8, d.id, g.id)) break true;
        } else false;
        if (kept) continue;
        try gone(m.Garden, ctx, g.id);
        if (g.friend_code) |code| try gone(m.FriendCode, ctx, code);
        try gone(m.Gardener, ctx, g.id);
        removed += 1;
    }
    return .{ .loaded = in.gardens.len, .removed = removed };
}

fn put(comptime T: type, ctx: *bf.Ctx, id: []const u8, value: T, exists: bool) bf.FrameworkError!void {
    if (exists) {
        ctx.update(T, id, value) catch |err| return switch (err) {
            error.NotFound => error.StoreFailed,
            else => |e| e,
        };
    } else ctx.insertAs(T, id, value) catch |err| return switch (err) {
        error.Conflict => error.StoreFailed,
        else => |e| e,
    };
}

fn gone(comptime T: type, ctx: *bf.Ctx, id: []const u8) bf.FrameworkError!void {
    ctx.delete(T, id) catch |err| switch (err) {
        error.NotFound => {},
        else => |e| return e,
    };
}
