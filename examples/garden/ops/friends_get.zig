//! friends.get

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "friends.get",
    .doc = "The caller's friend code to share, and their friends (five at most), oldest friendship first.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct { code: []const u8, friends: []const m.Friend },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/friends" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const g = (try ctx.read(m.Gardener, me)) orelse return error.StoreFailed;
    return .{ .code = g.friend_code orelse "", .friends = try m.friendsOf(ctx, me) };
}
