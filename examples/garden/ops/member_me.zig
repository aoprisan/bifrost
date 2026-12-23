//! member.me

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "member.me",
    .doc = "Who the caller is in the garden, and the garden's name.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct { garden: []const u8, member: m.Member },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/me" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const garden = (try ctx.read(m.Garden, m.the_garden)) orelse return error.StoreFailed;
    return .{ .garden = garden.name, .member = try m.me(ctx) };
}
