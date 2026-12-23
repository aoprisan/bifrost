//! bed.release

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "bed.release",
    .doc = "Give a bed up, for someone else to take. What grows there stays on record. Its holder can, and any organiser.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = m.BedOut,
    .Errors = error{ NoSuchBed, NotYours },
    .next = .{ .NoSuchBed = .{ .op = "bed.list", .why = "list the beds to find its label" } },
    .http = .{ .method = .POST, .path = "/api/beds/{id}/release", .idempotency = .optional, .errors = .{ .NoSuchBed = 404, .NotYours = 403 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const id = (try m.label(ctx.arena, in.id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    var bed = (try ctx.read(m.Bed, id)) orelse return ctx.fail(error.NoSuchBed, "there is no such bed");
    const caller = try m.me(ctx);
    const mine = if (bed.holder) |h| std.mem.eql(u8, h, caller.id) else false;
    if (!mine and !caller.organiser) return ctx.fail(error.NotYours, "that bed is not yours");
    bed.holder = null;
    try m.save(ctx, m.Bed, bed);
    try ctx.notify(null, .{ .type = "beds" });
    return m.bedOut(ctx, bed);
}
