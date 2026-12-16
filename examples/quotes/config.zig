//! The quotes app's configuration: `quotes.zon` (or `QUOTES_CONFIG`), with overrides
//! from `QUOTES_SECTION__KEY` variables (`bf.config.load`).

pub const Config = struct {
    server: struct {
        address: []const u8 = "127.0.0.1",
        port: u16 = 8090,
        db: []const u8 = ":memory:",
    } = .{},
    /// The tick source: a TCP peer sending one JSON quote per line
    /// (`quotes source` serves fake ones).
    source: struct {
        host: []const u8 = "127.0.0.1",
        port: u16 = 9100,
        /// No tick for this long marks every quote stale and reconnects.
        stale_ms: u32 = 2000,
    } = .{},
    tickers: []const []const u8 = &.{ "AAPL", "SPY", "QQQ" },
    live: struct {
        /// Per client and ticker, at most one quote per this many milliseconds.
        throttle_ms: u32 = 250,
        max_connections: u32 = 256,
    } = .{},
    /// The sink: quotes copied to an MQTT-like broker (here a fake that counts).
    sink: struct {
        interval_ms: u32 = 1000,
        topic: []const u8 = "septar/quotes",
    } = .{},
    /// The fake source's ticks (`quotes source`).
    fake: struct {
        port: u16 = 9100,
        tick_ms: u32 = 100,
        seed: u64 = 7,
    } = .{},
};
