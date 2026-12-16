//! plant.identify

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");
const services = @import("../services.zig");

pub const Op = bf.op(.{
    .name = "plant.identify",
    .doc = "Identify the plant in a photograph (the raw JPEG or PNG as the body) on the server's Pl@ntNet key; a few a day per gardener.",
    .effects = &.{ .write, .external },
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { photo: []const u8 },
    .Output = services.IdResponse,
    .Errors = error{ Invalid, Rationed },
    .http = .{
        .method = .POST,
        .path = "/v1/identify",
        .body = .{ .raw = "photo" },
        .max_body = m.max_photo,
        .idempotency = .optional,
        .errors = .{ .Invalid = 400, .Rationed = 429 },
    },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    if (in.photo.len == 0) return ctx.fail(error.Invalid, "send a photograph");
    const day = @divTrunc(m.nowMs(ctx), std.time.ms_per_day);
    const key = try std.fmt.allocPrint(ctx.arena, "{s}/{d}", .{ ctx.caller().?, day });
    if (try ctx.read(m.IdentifyUse, key)) |u| {
        if (u.count >= m.identify_per_day) return ctx.fail(error.Rationed, "that’s today’s identifications — try again tomorrow");
        ctx.update(m.IdentifyUse, key, .{ .count = u.count + 1 }) catch |err| return switch (err) {
            error.NotFound => error.StoreFailed,
            else => |e| e,
        };
    } else ctx.insertAs(m.IdentifyUse, key, .{ .count = 1 }) catch |err| return switch (err) {
        error.Conflict => error.StoreFailed,
        else => |e| e,
    };
    return ctx.external(services.PlantNet, .{ .image = in.photo });
}
