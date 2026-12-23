//! player.list

const bf = @import("bifrost");
const m = @import("../model.zig");

const PlayerOut = @import("player_provision.zig").PlayerOut;

pub const Op = bf.op(.{
    .name = "player.list",
    .doc = "The players the game has provisioned, 100 at a time; or, with `external_id`, that one, or an empty list. The game's server or the operator.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct { external_id: ?[]const u8 = null, cursor: ?[]const u8 = null },
    .Output = struct { players: []const PlayerOut, next_cursor: ?[]const u8 },
    .Errors = error{Forbidden},
    .http = .{ .method = .GET, .path = "/api/v1/economy/players", .errors = .{ .Forbidden = 403 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyGame(ctx);
    const page = try ctx.query(m.Player, .{ .where = .{ .external_id = bf.given(in.external_id) }, .after = in.cursor, .limit = 100 });
    const players = try ctx.arena.alloc(PlayerOut, page.items.len);
    for (page.items, players) |p, *o| o.* = @import("player_provision.zig").out(p);
    return .{ .players = players, .next_cursor = page.next };
}
