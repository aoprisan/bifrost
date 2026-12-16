//! The Garden game's multiplayer server on bifrost: the routes of aoprisan/garden's
//! Rust server (`server/src/api.rs`) for gardeners, the market, the inbox, gardens on
//! show and plant identification, with the same paths, bodies and `{"error": ...}`
//! answers, a WebSocket at `/v1/live` and CORS for the game's WebView
//! (docs/garden-port.md). `garden call demo.load @FILE` stands in for its `demos FILE`.
//!
//! Environment, as the Rust server reads it: `GARDEN_DB` (default `garden.db`),
//! `GARDEN_PORT` (8787), `GARDEN_ORIGINS` (comma-separated, default `*`).

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const admin = @import("admin.zig");
const services = @import("services.zig");

pub const info: bf.host.Info = .{
    .name = "garden",
    .description = "The Garden game's multiplayer server: gardeners, seed offers between them, an inbox of what happened, gardens to look at and plant identification.",
    .version = "0.1.0",
};

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const arena = init.arena.allocator();
    var origins: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, env.get("GARDEN_ORIGINS") orelse "*", ',');
    while (it.next()) |o| try origins.append(arena, std.mem.trim(u8, o, " "));
    const port = std.fmt.parseInt(u16, env.get("GARDEN_PORT") orelse "8787", 10) catch 8787;
    return bf.runWith(init, ops.all, admin.all, .{
        .port = port,
        .db_path = env.get("GARDEN_DB") orelse "garden.db",
        .info = info,
        .cors = .{ .origins = origins.items, .methods = "GET, POST, PUT, PATCH, DELETE, OPTIONS", .headers = "Authorization, Content-Type" },
        .live = .{ .path = "/v1/live", .presence = true, .auth = true },
        // The game's bodies are small; PUT /v1/garden and POST /v1/identify raise it.
        .max_body = 16 * 1024,
        .context_headers = &.{"cf-ipcountry"},
        .externals = bf.externals(.{ .{ services.GeoIp, services.geoFake }, .{ services.PlantNet, services.plantFake } }),
    });
}

test {
    _ = ops;
    _ = admin;
    _ = @import("model.zig");
    _ = @import("tests.zig");
}
