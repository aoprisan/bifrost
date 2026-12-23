//! member.remove

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "member.remove",
    .doc = "Take a member out of the garden: their beds are free again and their token stops working. Organisers can remove anyone, others only themselves. The last organiser stays.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { id: []const u8 },
    .Output = struct { beds_freed: []const []const u8 },
    .Errors = error{ NoSuchMember, NotYours, LastOrganiser },
    .next = .{ .NoSuchMember = .{ .op = "member.list", .why = "list the members to find the id" } },
    .http = .{ .method = .DELETE, .path = "/api/members/{id}", .status = 200, .idempotency = .optional, .errors = .{ .NoSuchMember = 404, .NotYours = 403, .LastOrganiser = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const caller = try m.me(ctx);
    const gone = (try ctx.read(m.Member, in.id)) orelse return ctx.fail(error.NoSuchMember, "nobody here has that id");
    if (!caller.organiser and !std.mem.eql(u8, caller.id, gone.id)) return ctx.fail(error.NotYours, "only an organiser can remove someone else");
    if (gone.organiser) {
        var others: usize = 0;
        for (try ctx.list(m.Member, m.max_members)) |x| {
            if (x.organiser and !std.mem.eql(u8, x.id, gone.id)) others += 1;
        }
        if (others == 0) return ctx.fail(error.LastOrganiser, "the garden needs an organiser; invite another one first");
    }
    const held = try ctx.find(m.Bed, "holder", gone.id, m.max_beds);
    const freed = try ctx.arena.alloc([]const u8, held.len);
    for (held, freed) |bed, *id| {
        var b = bed;
        b.holder = null;
        try m.save(ctx, m.Bed, b);
        id.* = b.id;
    }
    // An invitation made to sign them in again must not outlive them.
    for (try ctx.find(m.Invite, "member", gone.id, 1000)) |x| try m.drop(ctx, m.Invite, x.id);
    try m.drop(ctx, m.Member, gone.id);
    try ctx.revokeCredentials(gone.id);
    try ctx.notify(null, .{ .type = "members" });
    try ctx.notify(null, .{ .type = "beds" });
    return .{ .beds_freed = freed };
}
