//! notice.post

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "notice.post",
    .doc = "Pin a note of up to 500 characters on the board for every member to read. A member can have ten up at once.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { text: []const u8 },
    .Output = struct { id: []const u8 },
    .Errors = error{ Invalid, TooMany },
    .http = .{ .method = .POST, .path = "/api/notices", .status = 201, .idempotency = .optional, .errors = .{ .Invalid = 400, .TooMany = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const text = (try m.clean(ctx.arena, in.text, 500)) orelse return ctx.fail(error.Invalid, "a note has 1 to 500 characters");
    const me = ctx.caller().?;
    if ((try ctx.find(m.Notice, "by", me, m.max_notices_each)).len == m.max_notices_each)
        return ctx.fail(error.TooMany, std.fmt.comptimePrint("you have {d} notes up; take one down first", .{m.max_notices_each}));
    const id = try ctx.insert(m.Notice, .{ .text = bf.untrusted(text), .by = me, .at = m.nowMs(ctx) });
    try ctx.notify(null, .{ .type = "notices" });
    return .{ .id = id };
}
