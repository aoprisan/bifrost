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
    /// Close the connection with a WebSocket close `code` (1001 going away on
    /// shutdown, 1009 for a frame over `max_message`); null: the transport cannot.
    close: ?*const fn (ctx: *anyopaque, code: u16) void = null,
};

/// A client frame `{"op": "<name>", ...}` runs op `op` (`Options.commands`).
pub const Command = struct { name: []const u8, op: []const u8 };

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
    /// Ops a client runs by sending a text frame `{"op": "<name>", ...}`, e.g.
    /// `&.{ .{ .name = "subscribe", .op = "quotes.subscribe" } }`. The rest of the frame
    /// is the op's input. Such ops are read-only and see the connection (`Tx.subscribe`,
    /// `Tx.unsubscribe`, `Tx.topics`, `Tx.reply`). Empty: client frames are ignored.
    commands: []const Command = &.{},
    /// An op run when a connection opens, with the query string's parameters as its
    /// input (strings: `?symbols=AAPL,SPY` -> `{"symbols":"AAPL,SPY"}`); null: none.
    on_connect: ?[]const u8 = null,
    /// Per connection and key (`Hub.publishTopic`), at most one message per this many
    /// milliseconds: the newest waiting message wins, so a slow client skips values
    /// instead of queueing them. 0: every message is sent.
    throttle_ms: u32 = 0,
    /// Upgrades beyond this many open connections answer 503 `live_full`; 0: no limit.
    max_connections: u32 = 0,
    /// The largest client frame read; a larger one closes the connection with 1009.
    max_message: usize = 64 << 10,
};

pub const Hub = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    presence: bool = true,
    throttle_ns: i96 = 0,
    mutex: std.Io.Mutex = .init,
    conns: std.ArrayList(*Conn) = .empty,

    pub const Conn = struct {
        subject: []u8,
        sink: Sink,
        /// Topics this connection is subscribed to (`subscribe`).
        topics: std.ArrayList([]u8) = .empty,
        /// Per key: when the last message went out and the newest one waiting.
        keys: std.ArrayList(Throttled) = .empty,
        closed: bool = false,
    };

    const Throttled = struct { key: []u8, last_ns: i96, waiting: ?[]u8 = null };

    pub fn init(io: std.Io, gpa: std.mem.Allocator, options: Options) Hub {
        return .{ .io = io, .gpa = gpa, .presence = options.presence, .throttle_ns = @as(i96, options.throttle_ms) * std.time.ns_per_ms };
    }

    pub fn deinit(h: *Hub) void {
        for (h.conns.items) |c| h.free(c);
        h.conns.deinit(h.gpa);
    }

    fn free(h: *Hub, c: *Conn) void {
        h.gpa.free(c.subject);
        for (c.topics.items) |t| h.gpa.free(t);
        c.topics.deinit(h.gpa);
        for (c.keys.items) |k| {
            h.gpa.free(k.key);
            if (k.waiting) |w| h.gpa.free(w);
        }
        c.keys.deinit(h.gpa);
        h.gpa.destroy(c);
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
        h.free(c);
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

    /// Send `message` to every connection subscribed to `topic`, or to every
    /// connection when `topic` is null. With `throttle_ms` set and a `key`, a
    /// connection gets at most one message per key and window; the newest wins.
    pub fn publishTopic(h: *Hub, topic: ?[]const u8, key: ?[]const u8, message: []const u8) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const now = std.Io.Clock.awake.now(h.io).nanoseconds;
        for (h.conns.items) |c| {
            if (topic) |t| if (!subscribed(c, t)) continue;
            if (h.throttle_ns == 0 or key == null) {
                c.sink.send(c.sink.ctx, message);
                continue;
            }
            h.throttled(c, key.?, message, now) catch c.sink.send(c.sink.ctx, message);
        }
    }

    fn throttled(h: *Hub, c: *Conn, key: []const u8, message: []const u8, now: i96) !void {
        for (c.keys.items) |*k| if (std.mem.eql(u8, k.key, key)) {
            if (now - k.last_ns >= h.throttle_ns and k.waiting == null) {
                k.last_ns = now;
                c.sink.send(c.sink.ctx, message);
            } else {
                const copy = try h.gpa.dupe(u8, message);
                if (k.waiting) |w| h.gpa.free(w);
                k.waiting = copy;
            }
            return;
        };
        const k = try h.gpa.dupe(u8, key);
        errdefer h.gpa.free(k);
        try c.keys.append(h.gpa, .{ .key = k, .last_ns = now });
        c.sink.send(c.sink.ctx, message);
    }

    /// Send the throttled messages whose window has passed (`Hub.tick`).
    pub fn flush(h: *Hub) void {
        if (h.throttle_ns == 0) return;
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const now = std.Io.Clock.awake.now(h.io).nanoseconds;
        for (h.conns.items) |c| for (c.keys.items) |*k| {
            const w = k.waiting orelse continue;
            if (now - k.last_ns < h.throttle_ns) continue;
            c.sink.send(c.sink.ctx, w);
            h.gpa.free(w);
            k.waiting = null;
            k.last_ns = now;
        };
    }

    /// Send `message` to connection `c` alone (a command's reply), now.
    pub fn reply(h: *Hub, c: *Conn, message: []const u8) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        c.sink.send(c.sink.ctx, message);
    }

    /// Subscribe `c` to `topic`; subscribing twice is harmless.
    pub fn subscribe(h: *Hub, c: *Conn, topic: []const u8) !void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        if (subscribed(c, topic)) return;
        const t = try h.gpa.dupe(u8, topic);
        errdefer h.gpa.free(t);
        try c.topics.append(h.gpa, t);
    }

    /// Unsubscribe `c` from `topic`; returns whether it was subscribed.
    pub fn unsubscribe(h: *Hub, c: *Conn, topic: []const u8) bool {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (c.topics.items, 0..) |t, i| if (std.mem.eql(u8, t, topic)) {
            h.gpa.free(c.topics.orderedRemove(i));
            return true;
        };
        return false;
    }

    /// `c`'s topics, in the order subscribed, copied into `arena`.
    pub fn topicsOf(h: *Hub, arena: std.mem.Allocator, c: *Conn) ![]const []const u8 {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        const out = try arena.alloc([]const u8, c.topics.items.len);
        for (c.topics.items, out) |t, *o| o.* = try arena.dupe(u8, t);
        return out;
    }

    fn subscribed(c: *const Conn, topic: []const u8) bool {
        for (c.topics.items) |t| if (std.mem.eql(u8, t, topic)) return true;
        return false;
    }

    /// Close connection `c` with `code` (when its transport can).
    pub fn close(h: *Hub, c: *Conn, code: u16) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        closeLocked(c, code);
    }

    fn closeLocked(c: *Conn, code: u16) void {
        if (c.closed) return;
        c.closed = true;
        if (c.sink.close) |f| f(c.sink.ctx, code);
    }

    /// Close `subject`'s connections with `code` (1008: its credentials were revoked).
    pub fn closeSubject(h: *Hub, subject: []const u8, code: u16) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.conns.items) |c| if (std.mem.eql(u8, c.subject, subject)) closeLocked(c, code);
    }

    /// Close every connection with `code` (1001 going away, on shutdown).
    pub fn closeAll(h: *Hub, code: u16) void {
        h.mutex.lockUncancelable(h.io);
        defer h.mutex.unlock(h.io);
        for (h.conns.items) |c| closeLocked(c, code);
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

    /// Flush throttled messages every `poll_ns` and ping every `ping_ns`, until
    /// canceled. `host.serve` runs it for the transports.
    pub fn tick(h: *Hub, ping_ns: i64, poll_ns: i64) std.Io.Cancelable!void {
        var since_ping: i64 = 0;
        while (true) {
            try h.io.sleep(.fromNanoseconds(poll_ns), .awake);
            h.flush();
            since_ping += poll_ns;
            if (since_ping >= ping_ns) {
                since_ping = 0;
                h.pingAll();
            }
        }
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
    /// Set by the hub's `close`: the transport sends a close frame with this code.
    close_code: std.atomic.Value(u16) = .init(0),

    pub fn sink(o: *Outbox) Sink {
        return .{ .ctx = o, .send = send, .close = closeWith };
    }

    fn closeWith(ctx: *anyopaque, code: u16) void {
        const o: *Outbox = @ptrCast(@alignCast(ctx));
        o.close_code.store(code, .release);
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

test "hub: topics, throttling (newest wins), replies and close" {
    const testing = std.testing;
    var hub: Hub = .init(testing.io, testing.allocator, .{ .presence = false, .throttle_ms = 60_000 });
    defer hub.deinit();
    var a: Outbox = .{ .io = testing.io, .gpa = testing.allocator };
    defer a.deinit();
    var b: Outbox = .{ .io = testing.io, .gpa = testing.allocator };
    defer b.deinit();
    const ca = try hub.join("", a.sink());
    const cb = try hub.join("", b.sink());
    try hub.subscribe(ca, "quote:AAPL");
    try hub.subscribe(ca, "quote:AAPL");
    try hub.subscribe(cb, "quote:SPY");
    hub.publishTopic("quote:AAPL", "AAPL", "1");
    hub.publishTopic("quote:AAPL", "AAPL", "2");
    hub.publishTopic("quote:AAPL", "AAPL", "3");
    hub.publishTopic("quote:SPY", "SPY", "s");
    hub.publishTopic(null, null, "status");
    hub.reply(cb, "r");
    try testing.expect(hub.unsubscribe(ca, "quote:AAPL"));
    try testing.expect(!hub.unsubscribe(ca, "quote:AAPL"));
    hub.publishTopic("quote:AAPL", "AAPL", "4");
    hub.closeAll(1001);
    try testing.expectEqual(@as(u16, 1001), a.close_code.load(.acquire));

    const got_a = a.take();
    defer {
        for (got_a) |m| testing.allocator.free(m);
        testing.allocator.free(got_a);
    }
    // The second and third AAPL quotes wait for the window; only the first went out.
    try testing.expectEqual(@as(usize, 2), got_a.len);
    try testing.expectEqualStrings("1", got_a[0]);
    try testing.expectEqualStrings("status", got_a[1]);
    try testing.expectEqualStrings("3", ca.keys.items[0].waiting.?);
    const got_b = b.take();
    defer {
        for (got_b) |m| testing.allocator.free(m);
        testing.allocator.free(got_b);
    }
    try testing.expectEqual(@as(usize, 3), got_b.len);
    try testing.expectEqualStrings("r", got_b[2]);
    hub.leave(ca);
    hub.leave(cb);
}
