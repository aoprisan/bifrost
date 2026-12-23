//! job.get

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "job.get",
    .doc = "One job: what it took, what it makes, and when it is due. The player or the operator.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.Job,
    .Errors = error{ Forbidden, UnknownTrader, UnknownJob },
    .http = .{ .method = .GET, .path = "/api/v1/economy/jobs/{id}", .errors = .{ .Forbidden = 403, .UnknownTrader = 404, .UnknownJob = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const job = (try ctx.read(m.Job, in.id)) orelse return error.UnknownJob;
    _ = try m.actFor(ctx, job.trader_id, false);
    return job;
}
