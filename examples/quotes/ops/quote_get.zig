//! quote.get

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "quote.get",
    .doc = "The latest quote of one ticker (case-insensitive symbol). Unknown symbols answer 404 with `error` \"unknown symbol: XYZ\".",
    .effects = &.{.read},
    .Input = struct { symbol: []const u8 },
    .Output = m.Quote,
    .Errors = error{UnknownSymbol},
    .next = .{ .UnknownSymbol = .{ .op = "tickers.list", .why = "the symbols this server serves" } },
    .paths = .{ .UnknownSymbol = "/symbol" },
    .http = .{ .method = .GET, .path = "/api/v1/quotes/{symbol}", .errors = .{ .UnknownSymbol = 404 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const sym = try m.key(ctx.arena, in.symbol);
    return (try ctx.read(m.Quote, sym)) orelse
        ctx.fail(error.UnknownSymbol, try @import("std").fmt.allocPrint(ctx.arena, "unknown symbol: {s}", .{sym}));
}
