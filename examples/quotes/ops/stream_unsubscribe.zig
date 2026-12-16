//! stream.unsubscribe

const bf = @import("bifrost");
const stream = @import("stream.zig");

pub const Op = bf.op(.{
    .name = "stream.unsubscribe",
    .doc = "Client frame {\"op\":\"unsubscribe\",\"symbols\":[\"AAPL\"]}: remove symbols from this connection's stream, then send its subscriptions.",
    .effects = &.{.read},
    .live = true,
    .Input = struct { symbols: []const []const u8 },
    .Output = struct {},
    .Errors = error{UnknownSymbol},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try stream.change(ctx, in.symbols, false);
    try stream.report(ctx, false);
    return .{};
}
