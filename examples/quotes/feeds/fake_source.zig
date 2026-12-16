//! `quotes source`: a fake tick source on TCP, one JSON quote per line for each
//! configured ticker every `fake.tick_ms`, prices a random walk from `fake.seed`. Each
//! connection gets its own walk, so two runs with the same seed send the same ticks.

const std = @import("std");
const Io = std.Io;
const Config = @import("../config.zig").Config;

pub fn serve(io: Io, gpa: std.mem.Allocator, cfg: *const Config) !void {
    const ip = try Io.net.IpAddress.parse("0.0.0.0", cfg.fake.port);
    var server = try ip.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.log.info("quotes source: ticks on :{d}", .{cfg.fake.port});
    var group: Io.Group = .init;
    defer group.cancel(io);
    while (true) {
        const s = server.accept(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => continue,
        };
        group.concurrent(io, feed, .{ io, gpa, cfg, s }) catch s.close(io);
    }
}

fn feed(io: Io, gpa: std.mem.Allocator, cfg: *const Config, s: Io.net.Stream) Io.Cancelable!void {
    _ = gpa;
    defer s.close(io);
    var wbuf: [1024]u8 = undefined;
    var w = s.writer(io, &wbuf);
    var prng: std.Random.DefaultPrng = .init(cfg.fake.seed);
    const r = prng.random();
    var prices: [64]f64 = undefined;
    for (&prices, 0..) |*p, i| p.* = 100 + @as(f64, @floatFromInt(i)) * 50;
    var volume: i64 = 0;
    while (true) {
        for (cfg.tickers[0..@min(cfg.tickers.len, prices.len)], 0..) |sym, i| {
            prices[i] = @max(1, prices[i] + (r.float(f64) - 0.5));
            volume += r.intRangeAtMost(i64, 1, 100);
            const px = @round(prices[i] * 100) / 100;
            w.interface.print("{{\"symbol\":\"{s}\",\"bid\":{d:.2},\"ask\":{d:.2},\"last\":{d:.2},\"volume\":{d}}}\n", .{ sym, px - 0.01, px + 0.01, px, volume }) catch return;
        }
        w.interface.flush() catch return;
        try io.sleep(.fromMilliseconds(cfg.fake.tick_ms), .awake);
    }
}
