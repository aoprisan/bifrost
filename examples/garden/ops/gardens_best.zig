//! gardens.best

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Ranked = struct { id: []const u8, name: []const u8, charm: i64, garden: bool };

pub const Op = bf.op(.{
    .name = "gardens.best",
    .doc = "A country's gardens, the most charming first (demo gardens included); no token needed.",
    .effects = &.{.read},
    .Input = struct { country: ?[]const u8 = null, limit: ?i64 = null },
    .Output = struct { gardens: []const Ranked },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/best" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const country = (try m.cleanCountry(ctx.arena, in.country)) orelse return .{ .gardens = &.{} };
    const limit: usize = @intCast(std.math.clamp(in.limit orelse 50, 1, 200));
    const all = try ctx.find(m.Gardener, "country", country, 1_000_000);
    std.mem.sort(m.Gardener, all, {}, struct {
        fn lt(_: void, a: m.Gardener, b: m.Gardener) bool {
            return a.charm > b.charm or (a.charm == b.charm and a.created_at < b.created_at);
        }
    }.lt);
    var out: std.ArrayList(Ranked) = .empty;
    for (all[0..@min(limit, all.len)]) |g|
        try out.append(ctx.arena, .{ .id = g.id, .name = g.name, .charm = g.charm, .garden = (try ctx.read(m.Garden, g.id)) != null });
    return .{ .gardens = out.items };
}
