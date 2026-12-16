//! plant.identify

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");
const services = @import("../services.zig");

pub const Op = bf.op(.{
    .name = "plant.identify",
    .doc = "Identify the plant in a photograph (the raw JPEG or PNG as the body) on the server's Pl@ntNet key. Rationed each UTC day per gardener, per client address and for the whole server; a lookup Pl@ntNet could not answer counts against nobody.",
    .effects = &.{ .write, .external },
    .idempotency = .key_required,
    .auth = .required,
    .context = .{ .request = true },
    .Input = struct {
        /// The picture's bytes, base64 (the raw body, as the host passes it).
        photo: []const u8,
    },
    .Output = services.IdResponse,
    .Errors = error{ Invalid, Rationed, Upstream },
    .http = .{
        .method = .POST,
        .path = "/v1/identify",
        .body = .{ .raw = "photo" },
        .max_body = m.max_photo,
        .idempotency = .optional,
        .errors = .{ .Invalid = 400, .Rationed = 429, .Upstream = 502 },
    },
});

/// Whether the bytes start like a JPEG or a PNG: the only pictures Pl@ntNet takes.
pub fn isPicture(b: []const u8) bool {
    return std.mem.startsWith(u8, b, "\xff\xd8\xff") or std.mem.startsWith(u8, b, "\x89PNG\r\n\x1a\n");
}

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    // A raw body arrives base64-encoded (rule http-body-raw-string).
    const D = std.base64.standard.Decoder;
    const head_len = @min(in.photo.len, 16);
    var head = std.mem.zeroes([12]u8);
    const n = D.calcSizeForSlice(in.photo[0..head_len]) catch 0;
    D.decode(head[0..n], in.photo[0..head_len]) catch {};
    if (!isPicture(head[0..n])) return ctx.fail(error.Invalid, "that isn’t a JPEG or PNG picture");
    const day = @divTrunc(m.nowMs(ctx), std.time.ms_per_day);
    const all = try std.fmt.allocPrint(ctx.arena, "all/{d}", .{day});
    const mine = try std.fmt.allocPrint(ctx.arena, "g:{s}/{d}", .{ ctx.caller().?, day });
    const ip: ?[]const u8 = if (ctx.request().client_ip) |a|
        try std.fmt.allocPrint(ctx.arena, "ip:{s}/{d}", .{ a, day })
    else
        null;
    if (try used(ctx, all) >= m.identify_per_day)
        return ctx.fail(error.Rationed, "the server’s plant identification is spent for today — try again tomorrow");
    if (try used(ctx, mine) >= m.identify_per_gardener)
        return ctx.fail(error.Rationed, try std.fmt.allocPrint(ctx.arena, "that’s your {d} identifications for today — try again tomorrow", .{m.identify_per_gardener}));
    if (ip) |k| if (try used(ctx, k) >= m.identify_per_ip)
        return ctx.fail(error.Rationed, "this network has had its identifications for today — try again tomorrow");
    try count(ctx, all);
    try count(ctx, mine);
    if (ip) |k| try count(ctx, k);
    // A failed call rolls the counts back with the rest of the transaction.
    return ctx.external(services.PlantNet, .{ .image = in.photo }) catch |err| switch (err) {
        error.ExternalFailed => ctx.fail(error.Upstream, "Pl@ntNet can’t be reached just now"),
        else => |e| e,
    };
}

fn used(ctx: *bf.Ctx, key: []const u8) bf.FrameworkError!i64 {
    return if (try ctx.read(m.IdentifyUse, key)) |u| u.count else 0;
}

fn count(ctx: *bf.Ctx, key: []const u8) bf.FrameworkError!void {
    if (try ctx.read(m.IdentifyUse, key)) |u| {
        ctx.update(m.IdentifyUse, key, .{ .count = u.count + 1 }) catch |err| return switch (err) {
            error.NotFound => error.StoreFailed,
            else => |e| e,
        };
    } else ctx.insertAs(m.IdentifyUse, key, .{ .count = 1 }) catch |err| return switch (err) {
        error.Conflict => error.StoreFailed,
        else => |e| e,
    };
}

test "isPicture" {
    try std.testing.expect(isPicture("\xff\xd8\xff\xe0rest"));
    try std.testing.expect(isPicture("\x89PNG\r\n\x1a\nrest"));
    try std.testing.expect(!isPicture("GIF89a"));
}
