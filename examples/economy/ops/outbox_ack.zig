//! outbox.ack

const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "outbox.ack",
    .doc = "Say that facts up to `through` are dealt with: `outbox.read` without `after` goes on behind them. Never goes back. The game's server or the operator.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct {
        through: i64,

        pub const constraints = .{ .through = .{ .min = 0 } };
    },
    .Output = struct { cursor: i64, oldest: i64, latest: i64, pending: i64, dropped: i64, cap: i64 },
    .Errors = error{Forbidden},
    .http = .{ .method = .POST, .path = "/api/v1/economy/outbox/ack", .idempotency = .optional, .errors = .{ .Forbidden = 403 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    try m.onlyGame(ctx);
    var box = (try ctx.read(m.Outbox, m.the_outbox)) orelse return error.StoreFailed;
    const to = @min(in.through, box.latest);
    if (to > box.cursor) {
        box.cursor = to;
        try m.save(ctx, m.Outbox, box);
    }
    const oldest = if (box.latest == 0) 0 else @max(1, box.latest - m.outbox_cap + 1);
    return .{ .cursor = box.cursor, .oldest = oldest, .latest = box.latest, .pending = box.latest - box.cursor, .dropped = box.dropped, .cap = m.outbox_cap };
}
