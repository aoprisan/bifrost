//! player.provision

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "player.provision",
    .doc = "Give a player of the game an account, a wallet and an inventory, all under one id, and the key that acts for them. Safe at every login: for a player who has one already it answers the same ids, `created` false and no key. The wallet starts empty. The game's server or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { external_id: []const u8, name: ?[]const u8 = null },
    .Output = PlayerOut,
    .Errors = error{ Forbidden, BadRequest },
    .http = .{ .method = .POST, .path = "/api/v1/economy/players", .idempotency = .optional, .errors = .{ .Forbidden = 403, .BadRequest = 400 } },
});

pub const PlayerOut = struct {
    external_id: []const u8,
    user_id: []const u8,
    account_id: []const u8,
    trader_id: []const u8,
    wallet_id: []const u8,
    created_at_ms: i64,
    created: bool = false,
    api_key: ?[]const u8 = null,
};

pub fn out(p: m.Player) PlayerOut {
    return .{ .external_id = p.external_id, .user_id = p.id, .account_id = p.id, .trader_id = p.id, .wallet_id = p.id, .created_at_ms = p.created_at_ms };
}

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyGame(ctx);
    const external_id = m.clean(in.external_id, 128) orelse return ctx.fail(error.BadRequest, "an external_id is 1 to 128 characters");
    const known = try ctx.find(m.Player, "external_id", external_id, 1);
    if (known.len == 1) return out(known[0]);
    var p: m.Player = .{
        .external_id = external_id,
        .name = if (m.clean(in.name, 64)) |n| bf.untrusted(n) else null,
        .created_at_ms = m.nowMs(ctx),
    };
    p.id = try ctx.insert(m.Player, p);
    try m.add(ctx, m.Wallet, p.id, .{ .kind = .player });
    var answer = out(p);
    answer.created = true;
    answer.api_key = try ctx.issueCredential(p.id);
    return answer;
}
