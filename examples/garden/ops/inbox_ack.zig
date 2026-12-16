//! inbox.ack

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "inbox.ack",
    .doc = "The caller's device has applied these inbox entries (offer, swap, gift and present ids): stop reporting them. Answers how many changed.",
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
        n += try ackSocial(ctx, me, id);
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

/// The swap, gift and present side of an ack.
fn ackSocial(ctx: *bf.Ctx, me: []const u8, id: []const u8) bf.FrameworkError!usize {
    var n: usize = 0;
    if (try ctx.read(m.Swap, id)) |found| {
        var w = found;
        var changed = false;
        if (std.mem.eql(u8, w.owner, me) and std.mem.eql(u8, w.state, "done") and !w.owner_acked) {
            w.owner_acked = true;
            changed = true;
            n += 1;
        }
        if (w.taker) |t| if (std.mem.eql(u8, t, me) and !w.taker_acked) {
            w.taker_acked = true;
            changed = true;
            n += 1;
        };
        if (changed) ctx.update(m.Swap, id, w) catch |err| switch (err) {
            error.NotFound => {},
            else => |e| return e,
        };
    }
    if (try ctx.read(m.Gift, id)) |found| if (std.mem.eql(u8, found.recipient, me) and !found.acked) {
        var x = found;
        x.acked = true;
        ctx.update(m.Gift, id, x) catch |err| switch (err) {
            error.NotFound => {},
            else => |e| return e,
        };
        n += 1;
    };
    if (try ctx.read(m.Present, id)) |found| if (std.mem.eql(u8, found.recipient, me) and !found.acked) {
        var p = found;
        p.acked = true;
        ctx.update(m.Present, id, p) catch |err| switch (err) {
            error.NotFound => {},
            else => |e| return e,
        };
        n += 1;
    };
    return n;
}
