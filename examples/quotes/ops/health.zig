//! server.health

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "server.health",
    .doc = "Is the server up: whether the quote source is connected, how many tickers it serves and how many quotes the sink has published.",
    .effects = &.{.read},
    .Input = struct {},
    .Output = struct { status: []const u8, source: []const u8, tickers: u32, sink_published: u64 },
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/health" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const src = (try ctx.read(m.Source, "source")) orelse m.Source{};
    const sink = (try ctx.read(m.SinkStats, "sink")) orelse m.SinkStats{};
    return .{
        .status = "ok",
        .source = if (src.connected) "connected" else "disconnected",
        .tickers = @intCast((try ctx.list(m.Ticker, 10_000)).len),
        .sink_published = sink.published,
    };
}
