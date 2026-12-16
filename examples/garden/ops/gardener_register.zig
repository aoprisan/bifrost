//! gardener.register

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");
const services = @import("../services.zig");

pub const Op = bf.op(.{
    .name = "gardener.register",
    .doc = "Put a gardener on the server under the id their device made; answers the bearer token that proves it is them from now on. The country comes from the address, else from the device's guess.",
    .effects = &.{ .write, .external },
    .idempotency = .key_required,
    .context = .{ .request = true },
    .Input = struct { id: []const u8, name: []const u8, home: ?[]const u8 = null, country: ?[]const u8 = null },
    .Output = struct { token: []const u8, gardener: m.Gardener },
    .Errors = error{ Invalid, Taken },
    .http = .{ .method = .POST, .path = "/v1/gardeners", .idempotency = .optional, .errors = .{ .Invalid = 400, .Taken = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const id = std.mem.trim(u8, in.id, " ");
    if (!m.validId(id)) return ctx.fail(error.Invalid, "that gardener id can’t be used");
    const name = (try m.cleanName(ctx.arena, in.name)) orelse return ctx.fail(error.Invalid, "a gardener needs a name");
    const country = (try countryOf(ctx)) orelse try m.cleanCountry(ctx.arena, in.country);
    const g: m.Gardener = .{ .id = id, .name = name, .home = try m.cleanHome(ctx.arena, in.home), .country = country };
    ctx.insertAs(m.Gardener, id, g) catch |err| return switch (err) {
        error.Conflict => ctx.fail(error.Taken, "that gardener is already on the server"),
        else => |e| e,
    };
    return .{ .token = try ctx.issueCredential(id), .gardener = g };
}

/// The country a request comes from: a trusted proxy's header, else the address.
pub fn countryOf(ctx: *bf.Ctx) bf.FrameworkError!?[]const u8 {
    const r = ctx.request();
    if (r.proxied) if (try m.cleanCountry(ctx.arena, r.header("cf-ipcountry"))) |c| return c;
    const ip = r.client_ip orelse return null;
    return (try ctx.external(services.GeoIp, .{ .ip = ip })).country;
}
