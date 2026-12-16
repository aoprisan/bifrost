//! garden.health

const std = @import("std");
const bf = @import("bifrost");

pub const Op = bf.op(.{
    .name = "garden.health",
    .doc = "Is the server up: its name and version, gardeners online now and seen in the last day, and what it offers.",
    .effects = &.{.read},
    .context = .{ .presence = true },
    .Input = struct {},
    .Output = struct { ok: bool, name: []const u8, version: []const u8, online: u64, active: u64, identify: bool, gifts: bool },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/v1/health" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const r = ctx.request();
    return .{ .ok = true, .name = "garden", .version = "0.1.0", .online = r.online, .active = r.active_day, .identify = true, .gifts = false };
}
