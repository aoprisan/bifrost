//! job.settle

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "job.settle",
    .doc = "Deliver the jobs that are due. The server calls it every second; nobody else can.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .every_ms = 1000,
    .Input = struct {},
    .Output = struct { delivered: usize },
    .Errors = error{},
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    // The rest waits a second, so that other calls get their turn.
    const due = try ctx.query(m.Job, .{ .where = .{ .status = .running, .due_at_ms = .{ .lte = m.nowMs(ctx) } }, .order_by = .due_at_ms, .limit = 200 });
    for (due.items) |job| try m.deliver(ctx, job);
    return .{ .delivered = due.items.len };
}
