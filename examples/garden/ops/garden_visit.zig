//! garden.visit

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "garden.visit",
    .doc = "Look at another gardener's garden: who they are and the garden as their device last sent it.",
    .effects = &.{.read},
    .Input = struct { id: []const u8 },
    .Output = struct { id: []const u8, name: []const u8, country: ?[]const u8, charm: i64, at: i64, garden: bf.Json },
    .Errors = error{NotFound},
    .http = .{ .method = .GET, .path = "/v1/gardens/{id}", .errors = .{ .NotFound = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const g = (try ctx.read(m.Garden, in.id)) orelse return ctx.fail(error.NotFound, "that garden hasn’t been shared yet");
    const who = (try ctx.read(m.Gardener, in.id)) orelse return ctx.fail(error.NotFound, "that garden hasn’t been shared yet");
    return .{ .id = who.id, .name = who.name, .country = who.country, .charm = who.charm, .at = g.updated_at, .garden = g.body };
}
