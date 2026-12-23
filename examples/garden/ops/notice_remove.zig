//! notice.remove

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "notice.remove",
    .doc = "Take a note off the board. Whoever wrote it can, and any organiser.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = struct { ok: bool },
    .Errors = error{ NoSuchNotice, NotYours },
    .next = .{ .NoSuchNotice = .{ .op = "notice.list", .why = "read the board to find the id" } },
    .http = .{ .method = .DELETE, .path = "/api/notices/{id}", .status = 200, .idempotency = .optional, .errors = .{ .NoSuchNotice = 404, .NotYours = 403 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const note = (try ctx.read(m.Notice, in.id)) orelse return ctx.fail(error.NoSuchNotice, "that note is off the board already");
    const caller = try m.me(ctx);
    if (!caller.organiser and !std.mem.eql(u8, note.by, caller.id)) return ctx.fail(error.NotYours, "only its writer or an organiser can take that note down");
    try m.drop(ctx, m.Notice, note.id);
    try ctx.notify(null, .{ .type = "notices" });
    return .{ .ok = true };
}
