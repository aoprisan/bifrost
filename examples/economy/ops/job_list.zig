//! job.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "job.list",
    .doc = "The caller's jobs, oldest first, finished ones included.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct { cursor: ?[]const u8 = null },
    .Output = struct { jobs: []const m.Job, next_cursor: ?[]const u8 },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/v1/economy/jobs" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const page = try ctx.query(m.Job, .{ .where = .{ .trader_id = ctx.caller().? }, .order_by = .started_at_ms, .after = in.cursor, .limit = 200 });
    return .{ .jobs = page.items, .next_cursor = page.next };
}
