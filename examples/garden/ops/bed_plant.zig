//! bed.plant

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "bed.plant",
    .doc = "Say what grows in a bed, replacing what was there: {\"rows\": [[\"tomato\", \"\"], [\"basil\", \"\"]]}, seen from above, at most 12 by 12 squares, \"\" for bare earth. Its holder can, and any organiser.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8, planting: bf.Json },
    .Output = m.BedOut,
    .Errors = error{ NoSuchBed, NotYours, Invalid },
    .next = .{ .NoSuchBed = .{ .op = "bed.list", .why = "list the beds to find its label" } },
    .http = .{ .method = .PUT, .path = "/api/beds/{id}/planting", .body = .{ .value = "planting" }, .idempotency = .optional, .errors = .{ .NoSuchBed = 404, .NotYours = 403, .Invalid = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const id = (try m.label(ctx.arena, in.id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    var bed = (try ctx.read(m.Bed, id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    const caller = try m.me(ctx);
    const mine = if (bed.holder) |h| std.mem.eql(u8, h, caller.id) else false;
    if (!mine and !caller.organiser) return ctx.fail(error.NotYours, "that bed is not yours");
    if (!m.isPlanting(in.planting.value)) return ctx.fail(error.Invalid, "send {\"rows\": [[\"tomato\", \"\"]]}: up to 12 rows of up to 12 names");
    bed.planting = in.planting;
    try m.save(ctx, m.Bed, bed);
    try ctx.notify(null, .{ .type = "beds" });
    return m.bedOut(ctx, bed);
}
