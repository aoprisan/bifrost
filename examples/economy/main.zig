//! A game's economy on bifrost: players with wallets and inventories, a catalogue,
//! recipes and jobs, budgets and rewards, and an outbox the game's server follows, in one
//! program and one database file (docs/economy.md). The keys come from
//! `economy call world.open`.
//!
//! Environment: `ECONOMY_DB` (default `economy.db`), `ECONOMY_ADDRESS` (127.0.0.1),
//! `ECONOMY_PORT` (8788), `ECONOMY_URL` (the address people use),
//! `ECONOMY_METRICS_TOKEN` (serves metrics when set).

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const admin = @import("admin.zig");

pub fn main(init: std.process.Init) !void {
    const env = init.environ_map;
    const port = std.fmt.parseInt(u16, env.get("ECONOMY_PORT") orelse "8788", 10) catch {
        std.log.err("ECONOMY_PORT is not a port number", .{});
        std.process.exit(2);
    };
    return bf.runWith(init, ops.all, admin.all, .{
        .address = env.get("ECONOMY_ADDRESS") orelse "127.0.0.1",
        .port = port,
        .db_path = env.get("ECONOMY_DB") orelse "economy.db",
        .info = .{
            .name = "economy",
            .description = "A game's economy: money that is conserved, goods that are bought, made and used up, rewards, and a log of what happened.",
            .version = "0.1.0",
            .public_url = env.get("ECONOMY_URL"),
        },
        .max_body = 64 * 1024,
        .metrics = if (env.get("ECONOMY_METRICS_TOKEN")) |t| .{ .token = t } else null,
        // Games poll; only calls that changed something, or failed, are kept.
        .trace = .writes,
    });
}

test {
    _ = ops;
    _ = admin;
    _ = @import("model.zig");
    _ = @import("tests.zig");
}
