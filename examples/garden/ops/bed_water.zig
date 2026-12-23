//! bed.water

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "bed.water",
    .doc = "Record that the caller has just watered a bed, theirs or anyone's. A bed watered in the last 12 hours answers AlreadyWatered, so two people do not drown it.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.BedOut,
    .Errors = error{ NoSuchBed, AlreadyWatered },
    .next = .{ .NoSuchBed = .{ .op = "bed.list", .why = "list the beds to find its label" } },
    .http = .{ .method = .POST, .path = "/api/beds/{id}/water", .idempotency = .optional, .errors = .{ .NoSuchBed = 404, .AlreadyWatered = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const id = (try m.label(ctx.arena, in.id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    var bed = (try ctx.read(m.Bed, id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    const now = m.nowMs(ctx);
    if (bed.watered_at) |at| if (now - at < m.just_watered_ms) {
        const who = if (bed.watered_by) |w| (try m.person(ctx, w)).name else null;
        const hours = @divTrunc(now - at, std.time.ms_per_hour);
        return ctx.fail(error.AlreadyWatered, try std.fmt.allocPrint(ctx.arena, "{s} watered it {s}", .{
            if (who) |n| n.value else "someone",
            if (hours == 0) "within the last hour" else try std.fmt.allocPrint(ctx.arena, "{d} hour{s} ago", .{ @as(u64, @intCast(hours)), if (hours == 1) "" else "s" }),
        }));
    };
    bed.watered_at = now;
    bed.watered_by = ctx.caller().?;
    try m.save(ctx, m.Bed, bed);
    try ctx.notify(null, .{ .type = "beds" });
    return m.bedOut(ctx, bed);
}
