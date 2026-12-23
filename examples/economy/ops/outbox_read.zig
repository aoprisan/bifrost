//! outbox.read

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "outbox.read",
    .doc = "What happened, numbered from 1, for the game's server to follow: money made, moved and paid, goods bought and used up, jobs that finished. Reads on from `after`, or from what was acknowledged. `gap` says that facts after `after` were dropped before this read. The game's server or the operator.",
    .effects = &.{.read},
    .auth = .required,
    .Input = struct {
        after: ?i64 = null,
        limit: u32 = 100,

        pub const constraints = .{ .limit = .{ .min = 1, .max = 1000 }, .after = .{ .min = 0 } };
    },
    .Output = struct { events: []const m.Fact, next: i64, cursor: i64, oldest: i64, latest: i64, pending: i64, dropped: i64, gap: bool, cap: i64 },
    .Errors = error{Forbidden},
    .http = .{ .method = .GET, .path = "/api/v1/economy/outbox", .errors = .{ .Forbidden = 403 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyGame(ctx);
    const box: m.Outbox = (try ctx.read(m.Outbox, m.the_outbox)) orelse .{};
    const after = in.after orelse box.cursor;
    const events = try ctx.listAfter(m.Fact, try m.factId(ctx, after), in.limit);
    const next = if (events.len > 0) events[events.len - 1].seq else after;
    const oldest = if (box.latest == 0) 0 else @max(1, box.latest - m.outbox_cap + 1);
    return .{ .events = events, .next = next, .cursor = box.cursor, .oldest = oldest, .latest = box.latest, .pending = @max(0, box.latest - next), .dropped = box.dropped, .gap = after + 1 < oldest, .cap = m.outbox_cap };
}
