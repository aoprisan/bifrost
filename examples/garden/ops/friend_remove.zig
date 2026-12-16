//! friend.remove

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "friend.remove",
    .doc = "Break a friendship, from either end. The gifts already given stay.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = struct { ok: bool },
    .Errors = error{NotFound},
    .http = .{ .method = .DELETE, .path = "/v1/friends/{id}", .idempotency = .optional, .errors = .{ .NotFound = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const pair = try m.pairId(ctx.arena, ctx.caller().?, in.id);
    ctx.delete(m.Friendship, pair) catch |err| return switch (err) {
        error.NotFound => ctx.fail(error.NotFound, "you aren’t friends"),
        else => |e| e,
    };
    try ctx.notify(in.id, .{ .type = "inbox" });
    return .{ .ok = true };
}
