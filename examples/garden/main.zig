//! A shared garden on bifrost: a community garden's members, beds, watering, seed shelf
//! and noticeboard, with its web page, in one program and one database file
//! (docs/garden.md). Members join with an invitation; the first one comes from
//! `garden call garden.open '{"name":"Elm Street"}'`.
//!
//! Environment: `GARDEN_DB` (default `garden.db`), `GARDEN_ADDRESS` (127.0.0.1),
//! `GARDEN_PORT` (8787), `GARDEN_URL` (the address people use), `GARDEN_METRICS_TOKEN`
//! (serves metrics when set).

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const admin = @import("admin.zig");

pub const live: bf.host.live.Options = .{ .path = "/api/live", .max_connections = 2000, .max_message = 1024 };

pub const site: bf.host.Site = .{
    .prefix = "/",
    .files = &.{
        .{ .path = "index.html", .body = @embedFile("web/index.html") },
        .{ .path = "app.js", .body = @embedFile("web/app.js") },
        .{ .path = "style.css", .body = @embedFile("web/style.css") },
    },
};

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const port = std.fmt.parseInt(u16, env.get("GARDEN_PORT") orelse "8787", 10) catch {
        std.log.err("GARDEN_PORT is not a port number", .{});
        std.process.exit(2);
    };
    return bf.runWith(init, ops.all, admin.all, .{
        .address = env.get("GARDEN_ADDRESS") orelse "127.0.0.1",
        .port = port,
        .db_path = env.get("GARDEN_DB") orelse "garden.db",
        .info = .{
            .name = "garden",
            .description = "A shared garden: its members, beds and who watered them, seeds to share and a noticeboard.",
            .version = "0.1.0",
            .public_url = env.get("GARDEN_URL"),
        },
        .site = site,
        .live = live,
        // seed.import raises it for itself.
        .max_body = 16 * 1024,
        .metrics = if (env.get("GARDEN_METRICS_TOKEN")) |t| .{ .token = t } else null,
        // The page reads after every change; only calls that changed something are kept.
        .trace = .writes,
    });
}

test {
    _ = ops;
    _ = admin;
    _ = @import("model.zig");
    _ = @import("tests.zig");
}
