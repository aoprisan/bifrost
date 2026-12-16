//! garden.checkin

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "garden.checkin",
    .doc = "The caller's first visit of `day` (their device's local day, 2026-11-26): a gift at every friend's tree. A second visit the same day, an earlier day, or a day no time zone has now gives none.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { day: []const u8 },
    .Output = struct { gifts: usize },
    .Errors = error{Invalid},
    .http = .{ .method = .POST, .path = "/v1/checkin", .idempotency = .optional, .errors = .{ .Invalid = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const now = m.nowMs(ctx);
    const day = std.mem.trim(u8, in.day, " ");
    const today = @divFloor(now, m.day_ms);
    const n = m.dayNumber(day) orelse return ctx.fail(error.Invalid, "that isn’t a day");
    if (@abs(n - today) > 1) return .{ .gifts = 0 };
    var g = (try ctx.read(m.Gardener, me)) orelse return error.StoreFailed;
    // A visit kept from past tomorrow (before this rule) counts as none.
    if (g.checkin) |last| {
        const tomorrow = try m.dayText(ctx.arena, today + 1);
        if (std.mem.order(u8, last, day) != .lt and std.mem.order(u8, last, tomorrow) != .gt) return .{ .gifts = 0 };
    }
    g.checkin = day;
    ctx.update(m.Gardener, me, g) catch |err| return switch (err) {
        error.NotFound => error.StoreFailed,
        else => |e| e,
    };
    var given: usize = 0;
    for (try m.friendsOf(ctx, me)) |f| {
        var pending: usize = 0;
        for (try ctx.find(m.Gift, "recipient", f.id, 1_000_000)) |x| {
            if (!x.acked) pending += 1;
        }
        if (pending >= m.max_pending_gifts) continue;
        _ = try ctx.insert(m.Gift, .{ .recipient = f.id, .giver = me, .day = day, .at = now });
        try ctx.notify(f.id, .{ .type = "inbox" });
        given += 1;
    }
    return .{ .gifts = given };
}
