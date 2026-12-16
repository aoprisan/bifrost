//! inbox.ack

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "inbox.ack",
    .doc = "The caller's device has applied these inbox entries (offer ids): stop reporting them. Answers how many changed.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct {
        ids: []const []const u8,
        pub const constraints = .{ .ids = .{ .max_items = 500 } };
    },
    .Output = struct { acked: usize },
    .Errors = error{},
    .http = .{ .method = .POST, .path = "/v1/inbox/ack", .idempotency = .optional },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const now = m.nowMs(ctx);
    var n: usize = 0;
    for (in.ids) |id| {
        var o = (try ctx.read(m.Offer, id)) orelse continue;
        const state = m.stateOf(o, now);
        var changed = false;
        if (std.mem.eql(u8, o.seller, me) and !o.seller_acked and (std.mem.eql(u8, state, "sold") or std.mem.eql(u8, state, "expired"))) {
            o.seller_acked = true;
            if (std.mem.eql(u8, state, "expired")) {
                o.state = "expired";
                o.settled_at = now;
            }
            changed = true;
        }
        if (o.buyer) |b| if (std.mem.eql(u8, b, me) and !o.buyer_acked) {
            o.buyer_acked = true;
            changed = true;
        };
        if (!changed) continue;
        ctx.update(m.Offer, id, o) catch |err| switch (err) {
            error.NotFound => continue,
            else => |e| return e,
        };
        n += 1;
    }
    return .{ .acked = n };
}
