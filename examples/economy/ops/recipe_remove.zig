//! recipe.remove

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "recipe.remove",
    .doc = "Forget a recipe. Jobs that run it still finish. Operator only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.Recipe,
    .Errors = error{ Forbidden, UnknownRecipe },
    .http = .{ .method = .DELETE, .path = "/api/v1/economy/admin/recipes/{id}", .status = 200, .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownRecipe = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyOperator(ctx);
    const id = (try m.code(ctx.arena, in.id, 24)) orelse return error.UnknownRecipe;
    const recipe = (try ctx.read(m.Recipe, id)) orelse return error.UnknownRecipe;
    ctx.delete(m.Recipe, id) catch return error.StoreFailed;
    return recipe;
}
