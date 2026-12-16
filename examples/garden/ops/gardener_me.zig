//! gardener.me

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "gardener.me",
    .doc = "Who the bearer token belongs to.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = m.Profile,
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/me" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    return m.profile((try ctx.read(m.Gardener, ctx.caller().?)) orelse return error.StoreFailed);
}
