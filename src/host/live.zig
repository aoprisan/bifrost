//! The live channel: a WebSocket per open client, by subject (`ServeOptions.live`).
//! Operations queue messages with `Tx.notify`; the host hands them to the subject's
//! connections (or to all) once the call commits. With `presence` on, a new
//! connection is greeted with `{"type":"hello","online":n}` and every connection is
//! told `{"type":"online","online":n}` when the count changes.
//!
//! The hub does no I/O itself: each transport gives it a `Sink` per connection that
//! must not block for long (it is called with the hub's lock held) and must copy the
//! message if it keeps it.

const std = @import("std");

/// Where the hub sends one connection's messages.
pub const Sink = struct {
    ctx: *anyopaque,
    send: *const fn (ctx: *anyopaque, message: []const u8) void,
    /// Send a WebSocket ping (`Hub.pingAll`); null when the transport pings by itself.
    ping: ?*const fn (ctx: *anyopaque) void = null,
};

/// How the live channel is served.
pub const Options = struct {
    /// The path a client opens the WebSocket on, e.g. "/v1/live".
    path: []const u8 = "/live",
    /// Greet new connections and broadcast the online count (`hello` / `online`).
    presence: bool = true,
    /// A connection must present a credential (`?token=` or `Authorization: Bearer`).
    auth: bool = true,
    /// How often the server pings each connection, so proxies keep it open.
    ping_ns: i64 = 25 * std.time.ns_per_s,
};

pub const Hub = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    presence: bool = true,
    mutex: std.Io.Mutex = .init,
    conns: std.ArrayList(*Conn) = .empty,

    pub const Conn = struct { subject: []u8, sink: Sink };

    pub fn init(io: std.Io, gpa: std.mem.Allocator, options: Options) Hub {
        return .{ .io = io, .gpa = gpa, .presence = options.presence };
    }

    pub fn deinit(h: *Hub) void {
        for (h.conns.items) |c| {
            h.gpa.free(c.subject);
            h.gpa.destroy(c);
        }
        h.conns.deinit(h.gpa);
    }

    /// Add a connection for `subject` ("" for an anonymous one). With presence on,
    /// it gets `hello` and everyone gets the new `online` count.
    pub fn join(h: *Hub, subject: []const u8, sink: Sink) !*Conn {
        const c = try h.gpa.create(Conn);
        errdefer h.gpa.destroy(c);
        c.* = .{ .subject = try h.gpa.dupe(u8, subject), .sink = sink };
        errdefer h.gpa.free(c.subject);
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        try h.conns.append(h.gpa, c);
        if (h.presence) {
            var buf: [64]u8 = undefined;
            sink.send(sink.ctx, std.fmt.bufPrint(&buf, "{{\"type\":\"hello\",\"online\":{d}}}", .{h.conns.items.len}) catch unreachable);
            h.sayOnline();
        }
        return c;
    }

    /// Remove a connection (its transport closed it).
    pub fn leave(h: *Hub, c: *Conn) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.conns.items, 0..) |x, i| if (x == c) {
            _ = h.conns.swapRemove(i);
            break;
        };
        h.gpa.free(c.subject);
        h.gpa.destroy(c);
        if (h.presence) h.sayOnline();
    }

    /// Send `message` to `to`'s connections, or to every connection when null.
    pub fn publish(h: *Hub, to: ?[]const u8, message: []const u8) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.conns.items) |c| {
            if (to) |t| if (!std.mem.eql(u8, t, c.subject)) continue;
            c.sink.send(c.sink.ctx, message);
        }
    }

    /// Ping every connection whose sink can (keeps idle sockets open through proxies).
    pub fn pingAll(h: *Hub) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.conns.items) |c| if (c.sink.ping) |p| p(c.sink.ctx);
    }

    /// Open connections.
    pub fn online(h: *Hub) usize {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        return h.conns.items.len;
    }

    fn sayOnline(h: *Hub) void {
        var buf: [64]u8 = undefined;
        const msg = std.fmt.bufPrint(&buf, "{{\"type\":\"online\",\"online\":{d}}}", .{h.conns.items.len}) catch unreachable;
        for (h.conns.items) |c| c.sink.send(c.sink.ctx, msg);
    }
};

/// A connection's queue, for transports that write from the connection's own task:
/// `send` copies the message in, the task `take`s and writes them.
pub const Outbox = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,
    items: std.ArrayList([]u8) = .empty,

    pub fn sink(o: *Outbox) Sink {
        return .{ .ctx = o, .send = send };
    }

    fn send(ctx: *anyopaque, message: []const u8) void {
        const o: *Outbox = @ptrCast(@alignCast(ctx));
        const copy = o.gpa.dupe(u8, message) catch return;
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        o.items.append(o.gpa, copy) catch o.gpa.free(copy);
    }

    /// The queued messages, oldest first; the caller frees each with `gpa` and the
    /// slice with `gpa`.
    pub fn take(o: *Outbox) [][]u8 {
        o.mutex.lockUncancelable(o.io);
        defer o.mutex.unlock(o.io);
        return o.items.toOwnedSlice(o.gpa) catch &.{};
    }

    pub fn deinit(o: *Outbox) void {
        for (o.items.items) |m| o.gpa.free(m);
        o.items.deinit(o.gpa);
    }
};

test "hub: hello, online counts, messages by subject" {
    const testing = std.testing;
    var hub: Hub = .init(testing.io, testing.allocator, .{});
    defer hub.deinit();
    var a: Outbox = .{ .io = testing.io, .gpa = testing.allocator };
    defer a.deinit();
    var b: Outbox = .{ .io = testing.io, .gpa = testing.allocator };
    defer b.deinit();
    const ca = try hub.join("gd_a", a.sink());
    const cb = try hub.join("gd_b", b.sink());
    hub.publish("gd_b", "{\"type\":\"inbox\"}");
    hub.publish(null, "{\"type\":\"market\"}");
    try testing.expectEqual(@as(usize, 2), hub.online());
    hub.leave(cb);
    hub.leave(ca);

    const got_a = a.take();
    defer {
        for (got_a) |m| testing.allocator.free(m);
        testing.allocator.free(got_a);
    }
    const want_a = [_][]const u8{ "{\"type\":\"hello\",\"online\":1}", "{\"type\":\"online\",\"online\":1}", "{\"type\":\"online\",\"online\":2}", "{\"type\":\"market\"}", "{\"type\":\"online\",\"online\":1}" };
    try testing.expectEqual(want_a.len, got_a.len);
    for (want_a, got_a) |w, g| try testing.expectEqualStrings(w, g);
    const got_b = b.take();
    defer {
        for (got_b) |m| testing.allocator.free(m);
        testing.allocator.free(got_b);
    }
    try testing.expectEqualStrings("{\"type\":\"inbox\"}", got_b[2]);
    try testing.expectEqualStrings("{\"type\":\"market\"}", got_b[3]);
}
