//! job.cancel

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "job.cancel",
    .doc = "Stop a job before it is due. The inputs are gone; of the cost comes back what its recipe said when it started, as far as the venue still holds it. The player or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.Job,
    .Errors = error{ Forbidden, UnknownTrader, UnknownJob, JobFinished, InsufficientFunds, BalanceCap },
    .http = .{ .method = .POST, .path = "/api/v1/economy/jobs/{id}/cancel", .idempotency = .optional, .errors = .{ .Forbidden = 403, .UnknownTrader = 404, .UnknownJob = 404, .JobFinished = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    var job = (try ctx.read(m.Job, in.id)) orelse return error.UnknownJob;
    _ = try m.actFor(ctx, job.trader_id, false);
    if (job.status != .running) return error.JobFinished;
    const promised: i64 = @intCast(@divFloor(@as(i128, job.cost_cents) * job.refund_bps, m.whole_bps));
    const refund = @min(promised, (try m.wallet(ctx, m.venue)).balance_cents);
    if (refund > 0) _ = try m.pay(ctx, .{ .from = m.venue, .to = job.account_id, .cents = refund, .out = .job_refund, .in = .job_refund, .memo = try m.print(ctx, "{s} cancelled", .{job.id}) });
    job.status = .cancelled;
    job.finished_at_ms = m.nowMs(ctx);
    job.refunded_cents = refund;
    try m.save(ctx, m.Job, job);
    return job;
}
