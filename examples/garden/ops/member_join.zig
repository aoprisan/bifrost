//! member.join

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "member.join",
    .doc = "Use an invitation: become a member of the garden and get the token that proves it is you from now on. An invitation made for a member signs them in again, under their name as it is.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { code: []const u8, name: ?[]const u8 = null },
    .Output = struct { token: []const u8, garden: []const u8, member: m.Member },
    .Errors = error{ BadInvite, NameNeeded, Full },
    .http = .{ .method = .POST, .path = "/api/join", .idempotency = .optional, .errors = .{ .BadInvite = 404, .NameNeeded = 400, .Full = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const code = try std.ascii.allocUpperString(ctx.arena, std.mem.trim(u8, in.code, " \t\r\n"));
    const invite = (try ctx.read(m.Invite, code)) orelse return bad(ctx);
    const now = m.nowMs(ctx);
    if (invite.expires_at < now) return bad(ctx);
    const garden = (try ctx.read(m.Garden, m.the_garden)) orelse return bad(ctx);
    const member = if (invite.member) |id|
        (try ctx.read(m.Member, id)) orelse return bad(ctx)
    else new: {
        const name = (try m.clean(ctx.arena, in.name orelse "", 40)) orelse
            return ctx.fail(error.NameNeeded, "say what the others should call you, in up to 40 characters");
        if ((try ctx.list(m.Member, m.max_members)).len == m.max_members) return ctx.fail(error.Full, "the garden has as many members as it can hold");
        var one: m.Member = .{ .name = bf.untrusted(name), .organiser = invite.organiser, .joined_at = now };
        one.id = try ctx.insert(m.Member, one);
        break :new one;
    };
    try m.drop(ctx, m.Invite, code);
    try ctx.notify(null, .{ .type = "members" });
    return .{ .token = try ctx.issueCredential(member.id), .garden = garden.name, .member = member };
}

fn bad(ctx: *bf.Ctx) error{BadInvite} {
    return ctx.fail(error.BadInvite, "that invitation was used, ran out, or never was; ask an organiser for a new one");
}
