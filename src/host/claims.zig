//! What calls hold while they wait for an outside service with the store lock released
//! (`App.execute`).
//!
//! Such a call may already have decided something on what it read ("this invoice is
//! unpaid, charge it"), so it claims the records it read and wrote. Until it ends, a
//! call that would write one of them, or go outside having read one, waits; reads go on.
//! So calls still act as if they ran one after another, and two calls never both charge
//! for the same invoice.
//!
//! What a call claims before it goes outside is also stored (`Store.saveHeld`). When the
//! server dies during the call, the next one starts with those claims in the hands of an
//! orphan: a holder without a call. The call sent again with its key adopts them; others
//! that need the records are refused until then, or until the orphan's time is up.

const std = @import("std");

/// A record, or with a null `id` a whole table (the call listed or queried it).
pub const Item = struct {
    table: []const u8,
    id: ?[]const u8,

    fn overlaps(a: Item, b: Item) bool {
        if (!std.mem.eql(u8, a.table, b.table)) return false;
        return a.id == null or b.id == null or std.mem.eql(u8, a.id.?, b.id.?);
    }
};

/// One call's claims: on its stack, from its first outside call until it ends.
pub const Holder = struct {
    items: std.ArrayList(Item) = .empty,
    listed: bool = false,
    next: ?*Holder = null,
    waits_for: ?*Holder = null,
    /// The call's claims are stored, and must be forgotten when it ends.
    stored: bool = false,
    /// Not null for an orphan: when others may stop caring (Unix ns).
    until_ns: ?i64 = null,
};

/// Held by whoever runs the call `op` with `idem_key`.
pub fn keyItem(arena: std.mem.Allocator, op: []const u8, idem_key: []const u8) error{OutOfMemory}!Item {
    return .{ .table = "\x00key", .id = try std.fmt.allocPrint(arena, "{s}\x00{s}", .{ op, idem_key }) };
}

/// Every call that holds claims. Used under the store lock only.
pub const Claims = struct {
    first: ?*Holder = null,
    released: std.Io.Condition = .init,

    /// A holder other than `self` that has claimed `item`.
    pub fn conflict(c: *const Claims, self: ?*const Holder, item: Item) ?*Holder {
        var at = c.first;
        while (at) |h| : (at = h.next) {
            if (h == self) continue;
            for (h.items.items) |i| if (i.overlaps(item)) return h;
        }
        return null;
    }

    /// Claim `item` for `h`. The caller checked `conflict`. Lives in `arena`, which must
    /// outlive `release`.
    pub fn add(c: *Claims, arena: std.mem.Allocator, h: *Holder, item: Item) error{OutOfMemory}!void {
        for (h.items.items) |i| {
            if (!std.mem.eql(u8, i.table, item.table)) continue;
            if (i.id == null or (item.id != null and std.mem.eql(u8, i.id.?, item.id.?))) return;
        }
        try h.items.append(arena, item);
        if (!h.listed) {
            h.listed = true;
            h.next = c.first;
            c.first = h;
        }
    }

    /// Wait until nobody but `self` claims `item`; `mutex` (the store lock, held) is
    /// released meanwhile. `error.Deadlock` when the holder itself waits for `self`,
    /// `error.InDoubt` when it is an orphan.
    pub fn wait(c: *Claims, io: std.Io, mutex: *std.Io.Mutex, self: *Holder, item: Item) error{ Deadlock, InDoubt }!void {
        while (c.conflict(self, item)) |other| {
            if (other.until_ns != null) return error.InDoubt;
            var at: ?*Holder = other;
            while (at) |h| : (at = h.waits_for) if (h == self) return error.Deadlock;
            self.waits_for = other;
            c.released.waitUncancelable(io, mutex);
            self.waits_for = null;
        }
    }

    /// Hand the claims of the orphan that holds `key` to `h`, its call sent again.
    pub fn adopt(c: *Claims, io: std.Io, arena: std.mem.Allocator, h: *Holder, key: Item) error{OutOfMemory}!void {
        const o = c.conflict(h, key) orelse return;
        if (o.until_ns == null) return;
        for (o.items.items) |i| try c.add(arena, h, i);
        h.stored = true;
        c.release(io, o);
    }

    /// Give up `h`'s claims and wake the calls that wait.
    pub fn release(c: *Claims, io: std.Io, h: *Holder) void {
        if (!h.listed) return;
        h.listed = false;
        var at = &c.first;
        while (at.*) |x| {
            if (x == h) at.* = h.next else at = &x.next;
        }
        at = &c.first;
        while (at.*) |x| : (at = &x.next) if (x.waits_for == h) {
            x.waits_for = null;
        };
        c.released.broadcast(io);
    }
};

const testing = std.testing;

test "claims: records, whole tables, release" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var c: Claims = .{};
    var a: Holder = .{};
    var b: Holder = .{};
    try c.add(arena, &a, .{ .table = "t", .id = "1" });
    try c.add(arena, &b, .{ .table = "u", .id = null });
    try testing.expectEqual(@as(?*Holder, &a), c.conflict(&b, .{ .table = "t", .id = "1" }));
    try testing.expectEqual(@as(?*Holder, &a), c.conflict(null, .{ .table = "t", .id = null }));
    try testing.expectEqual(@as(?*Holder, null), c.conflict(&a, .{ .table = "t", .id = "1" }));
    try testing.expectEqual(@as(?*Holder, null), c.conflict(null, .{ .table = "t", .id = "2" }));
    try testing.expectEqual(@as(?*Holder, &b), c.conflict(null, .{ .table = "u", .id = "9" }));
    // Each waiting for the other would never end.
    a.waits_for = &b;
    var m: std.Io.Mutex = .init;
    try testing.expectError(error.Deadlock, c.wait(testing.io, &m, &b, .{ .table = "t", .id = "1" }));
    c.release(testing.io, &b);
    try testing.expectEqual(@as(?*Holder, null), a.waits_for);
    try testing.expectEqual(@as(?*Holder, null), c.conflict(null, .{ .table = "u", .id = "9" }));
    c.release(testing.io, &a);
    try testing.expectEqual(@as(?*Holder, null), c.first);
}
