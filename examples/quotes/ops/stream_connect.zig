//! stream.connect

const bf = @import("bifrost");
const m = @import("../model.zig");
const stream = @import("stream.zig");

pub const Op = bf.op(.{
    .name = "stream.connect",
    .doc = "Run when a client opens /api/v1/ws: sends the source's status, then subscribes it to `?symbols=AAPL,SPY` (if given) and sends its subscriptions and a snapshot.",
    .effects = &.{.read},
    .live = true,
    .Input = struct { symbols: ?[]const u8 = null },
    .Output = struct {},
    .Errors = error{UnknownSymbol},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const src = (try ctx.read(m.Source, "source")) orelse m.Source{};
    try ctx.reply(m.Message.status(src.connected));
    const list = in.symbols orelse return .{};
    try stream.change(ctx, try stream.split(ctx.arena, list), true);
    try stream.report(ctx, true);
    return .{};
}
