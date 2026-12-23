//! bed.list

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "bed.list",
    .doc = "The beds by label: who holds each, what grows there and when it was last watered. dry = true lists only the ones that need water today.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct { dry: bool = false },
    .Output = struct { beds: []const m.BedOut },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/beds" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const now = m.nowMs(ctx);
    var out: std.ArrayList(m.BedOut) = .empty;
    for (try ctx.list(m.Bed, m.max_beds)) |b| {
        if (in.dry and !m.isDry(b, now)) continue;
        try out.append(ctx.arena, try m.bedOut(ctx, b));
    }
    return .{ .beds = out.items };
}
