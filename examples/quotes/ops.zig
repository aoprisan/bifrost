//! The quotes server's operations, one file each under ops/.

pub const all = .{
    @import("ops/health.zig"),
    @import("ops/tickers_list.zig"),
    @import("ops/quotes_list.zig"),
    @import("ops/quote_get.zig"),
    @import("ops/stream_connect.zig"),
    @import("ops/stream_subscribe.zig"),
    @import("ops/stream_unsubscribe.zig"),
    // bifrost: new ops go above this line
};
