//! garden.health

const bf = @import("bifrost");

pub const Op = bf.op(.{
    .name = "garden.health",
    .doc = "Is the server up, and how many people are looking at the garden now. Needs no sign-in, so it says nothing else.",
    .effects = &.{.read},
    .context = .{ .presence = true },
    .Input = struct {},
    .Output = struct { ok: bool, online: u64 },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/health" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    return .{ .ok = true, .online = ctx.request().online };
}
