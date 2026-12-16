//! friend.accept

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "friend.accept",
    .doc = "Accept a friend's code: you are friends both ways, each taking one of your five places. Answers the new friend.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { code: []const u8 },
    .Output = m.Friend,
    .Errors = error{ Invalid, Conflict },
    .http = .{ .method = .POST, .path = "/v1/friends/accept", .idempotency = .optional, .errors = .{ .Invalid = 400, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const code = try std.ascii.allocUpperString(ctx.arena, std.mem.trim(u8, in.code, " "));
    const owner = ((try ctx.read(m.FriendCode, code)) orelse return ctx.fail(error.Invalid, "no such friend code")).owner;
    if (std.mem.eql(u8, owner, me)) return ctx.fail(error.Conflict, "that’s your own code — give it to a friend");
    const pair = try m.pairId(ctx.arena, me, owner);
    if (try ctx.read(m.Friendship, pair) != null) return ctx.fail(error.Conflict, "you’re friends already");
    if ((try m.friendsOf(ctx, me)).len >= m.max_friends)
        return ctx.fail(error.Conflict, std.fmt.comptimePrint("{d} friends is the most — let one go first", .{m.max_friends}));
    if ((try m.friendsOf(ctx, owner)).len >= m.max_friends)
        return ctx.fail(error.Conflict, std.fmt.comptimePrint("they have {d} friends already", .{m.max_friends}));
    const lo, const hi = if (std.mem.order(u8, me, owner) == .lt) .{ me, owner } else .{ owner, me };
    ctx.insertAs(m.Friendship, pair, .{ .a = lo, .b = hi, .created_at = m.nowMs(ctx) }) catch |err| return switch (err) {
        error.Conflict => ctx.fail(error.Conflict, "you’re friends already"),
        else => |e| e,
    };
    try ctx.notify(owner, .{ .type = "inbox" });
    for (try m.friendsOf(ctx, me)) |f| if (std.mem.eql(u8, f.id, owner)) return f;
    return error.StoreFailed;
}
