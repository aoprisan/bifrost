//! recipe.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "recipe.list",
    .doc = "What can be made, of what, at what cost and how long it takes.",
    .effects = &.{.read},
    .Input = struct {},
    .Output = struct { recipes: []const m.Recipe },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/v1/economy/recipes" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    return .{ .recipes = try ctx.list(m.Recipe, 256) };
}
