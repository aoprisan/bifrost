//! A septar-shaped quote server on bifrost (docs/feeds.md): a task keeps a TCP
//! connection to a tick source and writes each quote as a memory record, clients read
//! them over REST (`/api/v1/quotes`) or stream them over a WebSocket (`/api/v1/ws`,
//! subscribe by symbol, throttled per ticker), and a second task copies fresh quotes to
//! a broker (a fake that counts). No tick for `source.stale_ms` marks every quote stale.
//!
//! `quotes serve` runs the server, `quotes source` the fake tick source. Configuration:
//! `quotes.zon` (or `QUOTES_CONFIG`), overridden by `QUOTES_SECTION__KEY` variables
//! (e.g. `QUOTES_SERVER__PORT=8091`, `QUOTES_TICKERS=AAPL,MSFT`).

const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");
const Config = @import("config.zig").Config;
const source = @import("feeds/source.zig");
const sink = @import("feeds/sink.zig");
const fake_source = @import("feeds/fake_source.zig");

pub const info: bf.host.Info = .{
    .name = "quotes",
    .description = "Live stock quotes relayed from a tick source: the latest quote per ticker over REST, and a WebSocket stream by symbol.",
    .version = "0.1.0",
};

/// The live channel: septar's `/api/v1/ws` protocol.
pub fn liveOptions(cfg: *const Config) bf.host.live.Options {
    return .{
        .path = "/api/v1/ws",
        .presence = false,
        .auth = false,
        .commands = &.{
            .{ .name = "subscribe", .op = "stream.subscribe" },
            .{ .name = "unsubscribe", .op = "stream.unsubscribe" },
        },
        .on_connect = "stream.connect",
        .throttle_ms = cfg.live.throttle_ms,
        .max_connections = cfg.live.max_connections,
    };
}

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const env = init.environ_map;
    const path = env.get("QUOTES_CONFIG") orelse "examples/quotes/quotes.zon";
    const cfg = try arena.create(Config);
    cfg.* = try bf.config.load(Config, init.io, arena, env, path, "QUOTES");

    const args = try init.minimal.args.toSlice(arena);
    if (args.len > 1 and std.mem.eql(u8, args[1], "source")) return fake_source.serve(init.io, init.gpa, cfg);

    return bf.run(init, ops.all, .{
        .address = cfg.server.address,
        .port = cfg.server.port,
        .db_path = cfg.server.db,
        .info = info,
        .live = liveOptions(cfg),
        // Reads are most of the traffic: keep traces of failures only.
        .trace = .writes,
        // septar answers unknown paths `{"error": "..."}` with 404.
        .not_found = .rest,
        .tasks = &.{
            bf.task("source", source.run, .{ .data = cfg, .restart = .{ .min_ms = 500, .max_ms = 5000 } }),
            bf.task("sink", sink.run, .{ .data = cfg }),
        },
    });
}

test {
    _ = ops;
    _ = @import("model.zig");
    _ = @import("tests.zig");
}
