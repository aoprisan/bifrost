//! stream.subscribe

const bf = @import("bifrost");
const stream = @import("stream.zig");

pub const Op = bf.op(.{
    .name = "stream.subscribe",
    .doc = "Client frame {\"op\":\"subscribe\",\"symbols\":[\"AAPL\"]}: add symbols to this connection's stream, then send its subscriptions and a snapshot of their quotes.",
    .effects = &.{.read},
    .live = true,
    .Input = struct { symbols: []const []const u8 },
    .Output = struct {},
    .Errors = error{UnknownSymbol},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try stream.change(ctx, in.symbols, true);
    try stream.report(ctx, true);
    return .{};
}
