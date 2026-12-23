//! bed.claim

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "bed.claim",
    .doc = "Take a free bed to look after. When two people ask at once, one gets it. A member holds three beds at most.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.BedOut,
    .Errors = error{ NoSuchBed, Held, TooMany },
    .next = .{ .NoSuchBed = .{ .op = "bed.list", .why = "list the beds to find its label" }, .Held = .{ .op = "bed.list", .why = "find a bed with no holder" } },
    .http = .{ .method = .POST, .path = "/api/beds/{id}/claim", .idempotency = .optional, .errors = .{ .NoSuchBed = 404, .Held = 409, .TooMany = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const id = (try m.label(ctx.arena, in.id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    var bed = (try ctx.read(m.Bed, id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    const me = ctx.caller().?;
    if (bed.holder) |h| return ctx.fail(error.Held, if (std.mem.eql(u8, h, me)) "you hold that bed already" else "someone else holds that bed");
    if ((try ctx.find(m.Bed, "holder", me, m.max_beds_held)).len == m.max_beds_held)
        return ctx.fail(error.TooMany, std.fmt.comptimePrint("{d} beds is the most one member can hold; give one up first", .{m.max_beds_held}));
    bed.holder = me;
    // Its water is counted from now, not from when it lay fallow.
    bed.watered_at = null;
    bed.watered_by = null;
    bed.since = m.nowMs(ctx);
    try m.save(ctx, m.Bed, bed);
    try ctx.notify(null, .{ .type = "beds" });
    return m.bedOut(ctx, bed);
}
