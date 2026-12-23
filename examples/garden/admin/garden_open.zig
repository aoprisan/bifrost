//! garden.open: an operator's op, run by `garden call garden.open '{"name": "..."}'`.

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "garden.open",
    .doc = "Open the garden under a name, or rename it, and make an invitation for an organiser. Run it again when no organiser can sign in any more.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { name: []const u8 },
    .Output = struct { organiser_code: []const u8, expires_at: i64 },
    .Errors = error{Invalid},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const name = (try m.clean(ctx.arena, in.name, 60)) orelse return ctx.fail(error.Invalid, "a garden's name has 1 to 60 characters");
    if (try ctx.read(m.Garden, m.the_garden)) |before| {
        var g = before;
        g.name = name;
        try m.save(ctx, m.Garden, g);
    } else ctx.insertAs(m.Garden, m.the_garden, .{ .name = name, .opened_at = m.nowMs(ctx) }) catch |err| return switch (err) {
        error.Conflict => error.StoreFailed,
        else => |e| e,
    };
    const invite = try m.newInvite(ctx, true, null);
    return .{ .organiser_code = invite.id, .expires_at = invite.expires_at };
}
