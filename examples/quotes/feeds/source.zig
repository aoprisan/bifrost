//! The source task: keeps a TCP connection to the tick source (`config.source`) and
//! turns each line into a quote. No tick for `stale_ms` (a partition, a dead peer)
//! marks every quote stale and reconnects, with the task's backoff.

const std = @import("std");
const Io = std.Io;
const bf = @import("bifrost");
const Config = @import("../config.zig").Config;
const ticks = @import("ticks.zig");

pub fn run(t: *bf.Task) !void {
    const cfg = t.data(Config);
    const io = t.io();
    try ticks.seed(t.feed, t.arena(), cfg.tickers);
    t.turn();
    const s = try t.connect(cfg.source.host, cfg.source.port, .fromMilliseconds(cfg.source.stale_ms));
    defer s.close(io);
    try ticks.connected(t.feed, t.arena(), true, t.now());
    // However this connection ends (a timeout, the peer, shutdown), clients hear it.
    defer ticks.connected(t.feed, t.arena(), false, t.now()) catch {};
    var rbuf: [4096]u8 = undefined;
    var reader = s.reader(io, &rbuf);
    while (true) {
        // No tick for `stale_ms`: error.Timeout, and the supervisor reconnects.
        const raw = try t.within(.fromMilliseconds(cfg.source.stale_ms), Io.Reader.takeDelimiterInclusive, .{ &reader.interface, '\n' });
        const line = std.mem.trimEnd(u8, raw, "\r\n");
        ticks.apply(t.feed, t.arena(), line, t.now()) catch |err| switch (err) {
            error.BadTick => std.log.warn("source: ignoring a bad line", .{}),
            else => return err,
        };
        t.turn();
    }
}
