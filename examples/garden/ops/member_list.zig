//! member.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "member.list",
    .doc = "Everyone in the garden, with how to reach those who say.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct { members: []const m.Member },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/members" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    return .{ .members = try ctx.list(m.Member, m.max_members) };
}
