//! invite.create

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "invite.create",
    .doc = "Make an invitation to pass on: one person can use it once, within 14 days. With member_id it signs that member in again (a lost phone) and signs their other devices out. Organisers only.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { organiser: bool = false, member_id: ?[]const u8 = null },
    .Output = struct { code: []const u8, expires_at: i64 },
    .Errors = error{ NotOrganiser, NoSuchMember },
    .next = .{ .NoSuchMember = .{ .op = "member.list", .why = "list the members to find the id" } },
    .http = .{ .method = .POST, .path = "/api/invites", .status = 201, .idempotency = .optional, .errors = .{ .NotOrganiser = 403, .NoSuchMember = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (!(try m.me(ctx)).organiser) return ctx.fail(error.NotOrganiser, "only an organiser can do that");
    if (in.member_id) |id| {
        if (try ctx.read(m.Member, id) == null) return ctx.fail(error.NoSuchMember, "nobody here has that id");
        if (std.mem.eql(u8, id, ctx.caller().?)) return ctx.fail(error.NoSuchMember, "you are signed in; ask another organiser, or run garden.open on the server");
        try ctx.revokeCredentials(id);
    }
    const invite = try m.newInvite(ctx, in.organiser and in.member_id == null, in.member_id);
    return .{ .code = invite.id, .expires_at = invite.expires_at };
}
