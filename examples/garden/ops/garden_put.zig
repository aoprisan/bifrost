//! garden.put

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "garden.put",
    .doc = "Keep the caller's garden, as their device draws it (a JSON object), for others to look at; replaces the last one.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { garden: bf.Json },
    .Output = struct { ok: bool },
    .Errors = error{Invalid},
    .http = .{
        .method = .PUT,
        .path = "/v1/garden",
        .body = .{ .value = "garden" },
        .max_body = m.max_garden_json + 4096,
        .idempotency = .optional,
        .errors = .{ .Invalid = 400 },
    },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    if (in.garden.value != .object) return ctx.fail(error.Invalid, "that garden can’t be kept");
    const g: m.Garden = .{ .body = in.garden, .updated_at = m.nowMs(ctx) };
    if (try ctx.read(m.Garden, me) != null) {
        ctx.update(m.Garden, me, g) catch |err| return switch (err) {
            error.NotFound => error.StoreFailed,
            else => |e| e,
        };
    } else ctx.insertAs(m.Garden, me, g) catch |err| return switch (err) {
        error.Conflict => error.StoreFailed,
        else => |e| e,
    };
    return .{ .ok = true };
}
