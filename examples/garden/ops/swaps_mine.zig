//! swaps.mine

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "swaps.mine",
    .doc = "The caller's own open swaps, oldest first.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {},
    .Output = struct { swaps: []const m.SwapOut },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/swaps/mine" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    var out: std.ArrayList(m.SwapOut) = .empty;
    for (try ctx.find(m.Swap, "owner", ctx.caller().?, 1_000_000)) |w|
        if (std.mem.eql(u8, w.state, "open")) try out.append(ctx.arena, try m.swapOut(ctx, w));
    return .{ .swaps = out.items };
}
