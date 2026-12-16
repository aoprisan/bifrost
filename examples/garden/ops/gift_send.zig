//! gift.send

const std = @import("std");
const bf = @import("bifrost");
const m = @import("../model.zig");

pub const Op = bf.op(.{
    .name = "gift.send",
    .doc = "A gift bought (a test purchase) for every friend: one present each, waiting at their tree. `purchase` is the device's id for it; sending it again makes nothing new and names the same friends.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .auth = .required,
    .Input = struct { purchase: []const u8, basket: m.Basket },
    .Output = struct { sent: usize, to: []const []const u8 },
    .Errors = error{ Invalid, Conflict },
    .http = .{ .method = .POST, .path = "/v1/gifts", .idempotency = .optional, .errors = .{ .Invalid = 400, .Conflict = 409 } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    const me = ctx.caller().?;
    const now = m.nowMs(ctx);
    const purchase = m.shortId(in.purchase) orelse return ctx.fail(error.Invalid, "that isn’t a purchase");
    const basket = try clean(ctx, in.basket);
    const mine = try ctx.find(m.Present, "giver", me, 1_000_000);
    // The same purchase again: what it did the first time.
    var before: std.ArrayList([]const u8) = .empty;
    for (mine) |p| if (std.mem.eql(u8, p.purchase, purchase)) try before.append(ctx.arena, try nameOf(ctx, p.recipient));
    if (before.items.len > 0) return .{ .sent = before.items.len, .to = before.items };
    const friends = try m.friendsOf(ctx, me);
    if (friends.len == 0) return ctx.fail(error.Conflict, "you have no friends to send it to yet");
    var today: std.ArrayList([]const u8) = .empty;
    for (mine) |p| if (p.at > now - m.day_ms) {
        for (today.items) |t| {
            if (std.mem.eql(u8, t, p.purchase)) break;
        } else try today.append(ctx.arena, p.purchase);
    };
    if (today.items.len >= m.max_purchases_a_day)
        return ctx.fail(error.Conflict, std.fmt.comptimePrint("{d} gifts a day is the most — send another tomorrow", .{m.max_purchases_a_day}));
    var to: std.ArrayList([]const u8) = .empty;
    for (friends) |f| {
        var pending: usize = 0;
        for (try ctx.find(m.Present, "recipient", f.id, 1_000_000)) |p| {
            if (!p.acked) pending += 1;
        }
        if (pending >= m.max_pending_presents) continue;
        _ = try ctx.insert(m.Present, .{ .recipient = f.id, .giver = me, .purchase = purchase, .basket = basket, .at = now });
        try ctx.notify(f.id, .{ .type = "inbox" });
        try to.append(ctx.arena, f.name);
    }
    if (to.items.len == 0) return ctx.fail(error.Conflict, "your friends have plenty of gifts waiting — try again when they’ve opened some");
    return .{ .sent = to.items.len, .to = to.items };
}

fn nameOf(ctx: *bf.Ctx, id: []const u8) ![]const u8 {
    return if (try ctx.read(m.Gardener, id)) |g| g.name else "";
}

/// A basket within bounds, or why not.
fn clean(ctx: *bf.Ctx, b: m.Basket) (error{Invalid} || bf.FrameworkError)!m.Basket {
    const id = m.shortId(b.id) orelse return ctx.fail(error.Invalid, "that isn’t a gift");
    if (b.petals < 0 or b.petals > 100_000 or b.digs < 0 or b.digs > 999) return ctx.fail(error.Invalid, "that gift is too big");
    if (b.boosts.len > 8) return ctx.fail(error.Invalid, "that gift holds too many boosts");
    const boosts = try ctx.arena.alloc(m.BasketBoost, b.boosts.len);
    for (b.boosts, boosts) |x, *o| {
        if (x.count < 1 or x.count > 20) return ctx.fail(error.Invalid, "that gift holds too many boosts");
        o.* = .{ .id = m.shortId(x.id) orelse return ctx.fail(error.Invalid, "that isn’t a boost"), .count = x.count };
    }
    if (b.petals == 0 and b.digs == 0 and boosts.len == 0) return ctx.fail(error.Invalid, "that gift is empty");
    const name = (try m.cleanText(ctx.arena, b.name, 40)) orelse "A gift";
    return .{ .id = id, .name = name, .petals = b.petals, .digs = b.digs, .boosts = boosts };
}
