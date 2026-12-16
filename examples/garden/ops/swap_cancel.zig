//! swap.cancel

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "swap.cancel",
    .doc = "Take one of your swaps back while it is open; repeating it is fine.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.SwapOut,
    .Errors = error{ NotFound, Conflict },
    .http = .{ .method = .DELETE, .path = "/v1/swaps/{id}", .idempotency = .optional, .errors = .{ .NotFound = 404, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    var w = (try ctx.read(m.Swap, in.id)) orelse return ctx.fail(error.NotFound, "no such swap");
    if (!std.mem.eql(u8, w.owner, ctx.caller().?)) return ctx.fail(error.NotFound, "no such swap");
    if (std.mem.eql(u8, w.state, "cancelled")) return m.swapOut(ctx, w);
    if (!std.mem.eql(u8, w.state, "open")) return ctx.fail(error.Conflict, "someone has already swapped for it");
    w.state = "cancelled";
    w.settled_at = m.nowMs(ctx);
    w.owner_acked = true;
    ctx.update(m.Swap, w.id, w) catch |err| return switch (err) {
        error.NotFound => ctx.fail(error.NotFound, "no such swap"),
        else => |e| e,
    };
    try ctx.notify(null, .{ .type = "market" });
    return m.swapOut(ctx, w);
}
