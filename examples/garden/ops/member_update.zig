//! member.update

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "member.update",
    .doc = "Change the caller's name, or how others can reach them (contact: null takes it away; leave it out to keep it). Every member sees both.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { name: ?[]const u8 = null, contact: bf.Maybe([]const u8) = .absent },
    .Output = m.Member,
    .Errors = error{Invalid},
    .http = .{ .method = .PATCH, .path = "/api/me", .idempotency = .optional, .errors = .{ .Invalid = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    var one = try m.me(ctx);
    if (in.name) |n| one.name = bf.untrusted((try m.clean(ctx.arena, n, 40)) orelse return ctx.fail(error.Invalid, "a name has 1 to 40 characters"));
    switch (in.contact) {
        .absent => {},
        .null => one.contact = null,
        .value => |c| one.contact = bf.untrusted((try m.clean(ctx.arena, c, 80)) orelse return ctx.fail(error.Invalid, "a contact has 1 to 80 characters; send null to take it away")),
    }
    try m.save(ctx, m.Member, one);
    try ctx.notify(null, .{ .type = "members" });
    return one;
}
