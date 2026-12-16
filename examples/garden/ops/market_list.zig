//! market.list

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "market.list",
    .doc = "Open offers, newest first, optionally of one seed key; no token needed.",
    .effects = &.{.read},
    .Input = struct { seed: ?[]const u8 = null, limit: ?i64 = null },
    .Output = struct { offers: []const m.OfferOut },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/market" },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const now = m.nowMs(ctx);
    const limit: usize = @intCast(std.math.clamp(in.limit orelse 100, 1, 200));
    const open = try ctx.find(m.Offer, "state", "open", 100_000);
    var out: std.ArrayList(m.OfferOut) = .empty;
    var i = open.len;
    while (i > 0 and out.items.len < limit) {
        i -= 1;
        const o = open[i];
        if (o.expires_at < now) continue;
        if (in.seed) |s| if (s.len > 0 and !std.mem.eql(u8, s, o.seed)) continue;
        try out.append(ctx.arena, try m.offerOut(ctx, o, now));
    }
    return .{ .offers = out.items };
}
