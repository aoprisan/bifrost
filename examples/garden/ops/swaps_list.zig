//! swaps.list

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "swaps.list",
    .doc = "A country's open swaps, oldest first; no token needed.",
    .effects = &.{.read},
    .Input = struct { country: ?[]const u8 = null, limit: ?i64 = null },
    .Output = struct { swaps: []const m.SwapOut },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/swaps" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const country = (try m.cleanCountry(ctx.arena, in.country)) orelse return .{ .swaps = &.{} };
    const limit: usize = @intCast(std.math.clamp(in.limit orelse 100, 1, 200));
    var out: std.ArrayList(m.SwapOut) = .empty;
    for (try ctx.find(m.Swap, "country", country, 1_000_000)) |w| {
        if (out.items.len == limit) break;
        if (std.mem.eql(u8, w.state, "open")) try out.append(ctx.arena, try m.swapOut(ctx, w));
    }
    return .{ .swaps = out.items };
}
