//! tickers.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "tickers.list",
    .doc = "The configured ticker symbols, in alphabetical order, as a bare JSON array of strings.",
    .effects = &.{.read},
    .Input = struct {},
    .Output = []const []const u8,
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/v1/tickers" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    const all = try ctx.list(m.Ticker, 10_000);
    const out = try ctx.arena.alloc([]const u8, all.len);
    for (all, out) |t, *o| o.* = t.symbol;
    return out;
}
