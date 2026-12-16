//! gardener.update

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");
const register = @import("gardener_register.zig");

pub const Op = bf.op(.{
    .name = "gardener.update",
    .doc = "Change the caller's name or home (home: null clears it; leave it out to keep it), report the garden's charm, and settle the country once when none is known.",
    .effects = &.{ .write, .external },
    .idempotency = .key_required,
    .auth = .required,
    .context = .{ .request = true },
    .Input = struct { name: ?[]const u8 = null, home: bf.Maybe([]const u8) = .absent, country: ?[]const u8 = null, charm: ?i64 = null },
    .Output = m.Profile,
    .Errors = error{Invalid},
    .http = .{ .method = .PATCH, .path = "/v1/me", .idempotency = .optional, .errors = .{ .Invalid = 400 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const id = ctx.caller().?;
    var g = (try ctx.read(m.Gardener, id)) orelse return error.StoreFailed;
    if (g.country == null) g.country = (try register.countryOf(ctx)) orelse try m.cleanCountry(ctx.arena, in.country);
    if (in.charm) |c| g.charm = std.math.clamp(c, 0, 1_000_000_000);
    if (in.name) |n| g.name = (try m.cleanName(ctx.arena, n)) orelse return ctx.fail(error.Invalid, "a gardener needs a name");
    switch (in.home) {
        .absent => {},
        .null => g.home = null,
        .value => |h| g.home = try m.cleanHome(ctx.arena, h),
    }
    ctx.update(m.Gardener, id, g) catch |err| return switch (err) {
        error.NotFound => error.StoreFailed,
        else => |e| e,
    };
    return m.profile(g);
}
