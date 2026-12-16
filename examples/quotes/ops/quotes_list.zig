//! quotes.list

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "quotes.list",
    .doc = "The latest quote of every configured ticker, as a bare JSON array ordered by symbol. Fields the source has not sent yet are null; `stale` is true while the source is disconnected.",
    .effects = &.{.read},
    .Input = struct {},
    .Output = []const m.Quote,
    .Errors = error{},
    .http = .{ .method = .GET, .path = "/api/v1/quotes" },
});

pub fn handle(ctx: *bf.Ctx, _: Op.Input) Op.Result {
    return ctx.list(m.Quote, 10_000);
}
