//! App tasks and feed writes (docs/feeds.md sections 2, 3 and 6).
//!
//! A task is long-running app work outside any call: a connection to an outside source
//! that writes what it hears into the store (`Feed`) and publishes it on the live
//! channel. `host.serve` starts every task of `ServeOptions.tasks`, restarts one that
//! fails after a backoff, and stops them all on shutdown. Task code may do I/O (it is
//! not an op), but everything goes through the `Io` it is given, so a task runs on
//! `host.Sim` and norn like the transport does.

const std = @import("std");
const Io = std.Io;
const store_mod = @import("store.zig");
const live = @import("live.zig");

const log = std.log.scoped(.bifrost);

/// How a failed task is restarted: after `min_ms`, doubling up to `max_ms` while it
/// keeps failing; a run that lasted longer than `max_ms` starts the backoff over.
pub const Restart = struct {
    min_ms: u32 = 1000,
    max_ms: u32 = 60_000,
};

/// One app task (`ServeOptions.tasks`).
pub const Task = struct {
    /// Named in logs: "task ibkr failed: ConnectionRefused; restarting in 2000 ms".
    name: []const u8,
    /// The task's body. Returning ends the task for good; an error restarts it after
    /// the backoff; `error.Canceled` (from `TaskCtx.sleep` on shutdown) ends it.
    run: *const fn (*TaskCtx) anyerror!void,
    restart: Restart = .{},
    /// App data the task reads through `TaskCtx.data` (its config, say); null: none.
    data: ?*const anyopaque = null,
};

/// A shutdown request (SIGINT/SIGTERM in `bf.run`, or a test). Set it once; the
/// server stops accepting, closes live connections with 1001 and stops its tasks.
pub const Shutdown = struct {
    requested: std.atomic.Value(bool) = .init(false),

    pub fn request(s: *Shutdown) void {
        s.requested.store(true, .release);
    }

    pub fn isRequested(s: *const Shutdown) bool {
        return s.requested.load(.acquire);
    }

    /// Return once a shutdown is requested (polls every 50 ms), or `error.Canceled`.
    pub fn wait(s: *const Shutdown, io: Io) Io.Cancelable!void {
        while (!s.isRequested()) try io.sleep(.fromMilliseconds(50), .awake);
    }
};

/// Writes from outside any call: records put or deleted under the store lock, in one
/// SQLite transaction per batch, with no idempotency row and no trace (a feed is not a
/// call). Records still get new versions, so a plan that read one goes `plan_stale`.
pub const Feed = struct {
    io: Io,
    gpa: std.mem.Allocator,
    store: *store_mod.Store,
    /// The live channel, for `publish`; null when it is not served.
    hub: ?*live.Hub = null,

    /// Start a batch: holds the store lock until `commit` or `deinit`. Keep it short
    /// (no I/O inside): every call waits for it.
    pub fn batch(f: *const Feed) store_mod.Error!Batch {
        f.store.mutex.lockUncancelable(f.io);
        errdefer f.store.mutex.unlock(f.io);
        // Its source sends newer values anyway, so it does not wait for the disk.
        f.store.sync(false);
        errdefer f.store.sync(true);
        try f.store.begin();
        return .{ .feed = f.* };
    }

    /// Insert or replace record `id` of `table` (JSON `body`), in a batch of its own.
    pub fn put(f: *const Feed, table: []const u8, id: []const u8, body: []const u8) store_mod.Error!void {
        var b = try f.batch();
        defer b.deinit();
        try b.put(table, id, body);
        try b.commit();
    }

    /// Delete record `id` of `table` if it exists, in a batch of its own.
    pub fn delete(f: *const Feed, table: []const u8, id: []const u8) store_mod.Error!void {
        var b = try f.batch();
        defer b.deinit();
        try b.delete(table, id);
        try b.commit();
    }

    /// Record `id` of `table` (its JSON), or null; read under the store lock.
    pub fn get(f: *const Feed, arena: std.mem.Allocator, table: []const u8, id: []const u8) store_mod.Error!?[]const u8 {
        f.store.mutex.lockUncancelable(f.io);
        defer f.store.mutex.unlock(f.io);
        var tx: store_mod.Tx = .{ .store = f.store, .arena = arena, .mode = .plan, .op = "", .id_seed = "" };
        return tx.get(table, id);
    }

    /// Up to `limit` records of `table` (their JSON), ordered by id.
    pub fn list(f: *const Feed, arena: std.mem.Allocator, table: []const u8, limit: usize) store_mod.Error![]const []const u8 {
        f.store.mutex.lockUncancelable(f.io);
        defer f.store.mutex.unlock(f.io);
        var tx: store_mod.Tx = .{ .store = f.store, .arena = arena, .mode = .plan, .op = "", .id_seed = "" };
        return tx.list(table, limit);
    }

    /// Send `message` (JSON) on the live channel now: to every connection subscribed to
    /// `topic`, or to every connection when `topic` is null. `key` is what throttling
    /// merges on (`live.Options.throttle_ms`), e.g. a ticker. No-op without a channel.
    pub fn publish(f: *const Feed, topic: ?[]const u8, key: ?[]const u8, message: []const u8) void {
        const hub = f.hub orelse return;
        hub.publishTopic(topic, key, message);
    }
};

/// A feed's writes in one transaction (`Feed.batch`). `publish`es are sent after
/// `commit`, in order; `deinit` without `commit` rolls everything back.
pub const Batch = struct {
    feed: Feed,
    done: bool = false,
    queued: std.ArrayList(Queued) = .empty,

    const Queued = struct { topic: ?[]u8, key: ?[]u8, message: []u8 };

    pub fn put(b: *Batch, table: []const u8, id: []const u8, body: []const u8) store_mod.Error!void {
        try b.feed.store.put(table, id, body);
    }

    pub fn delete(b: *Batch, table: []const u8, id: []const u8) store_mod.Error!void {
        _ = try b.feed.store.remove(table, id);
    }

    /// `Feed.publish`, once the batch commits.
    pub fn publish(b: *Batch, topic: ?[]const u8, key: ?[]const u8, message: []const u8) error{OutOfMemory}!void {
        const gpa = b.feed.gpa;
        const m = try gpa.dupe(u8, message);
        errdefer gpa.free(m);
        const t = if (topic) |x| try gpa.dupe(u8, x) else null;
        errdefer if (t) |x| gpa.free(x);
        const k = if (key) |x| try gpa.dupe(u8, x) else null;
        errdefer if (k) |x| gpa.free(x);
        try b.queued.append(gpa, .{ .topic = t, .key = k, .message = m });
    }

    /// Commit the writes and send the queued messages (still under the store lock, so
    /// a command that answers with a snapshot never misses or repeats one).
    pub fn commit(b: *Batch) store_mod.Error!void {
        try b.feed.store.commit();
        b.done = true;
        for (b.queued.items) |q| b.feed.publish(q.topic, q.key, q.message);
    }

    /// Roll back unless committed, free the queue and release the store lock.
    pub fn deinit(b: *Batch) void {
        if (!b.done) b.feed.store.rollback();
        b.feed.store.sync(true);
        const gpa = b.feed.gpa;
        for (b.queued.items) |q| {
            gpa.free(q.message);
            if (q.topic) |t| gpa.free(t);
            if (q.key) |k| gpa.free(k);
        }
        b.queued.deinit(gpa);
        b.feed.store.mutex.unlock(b.feed.io);
    }
};

/// What a running task gets (`bf.Task` in the framework).
pub const TaskCtx = struct {
    io: Io,
    gpa: std.mem.Allocator,
    name: []const u8,
    feed: Feed,
    shutdown: ?*const Shutdown = null,
    /// `Task.data`.
    data_ptr: ?*const anyopaque = null,
    arena_state: std.heap.ArenaAllocator,

    /// Memory for this turn of the task's loop; `turn` frees it.
    pub fn arena(t: *TaskCtx) std.mem.Allocator {
        return t.arena_state.allocator();
    }

    /// Free what `arena` handed out (call once per loop turn).
    pub fn turn(t: *TaskCtx) void {
        _ = t.arena_state.reset(.retain_capacity);
    }

    /// `Task.data` as a `*const T`.
    pub fn data(t: *const TaskCtx, comptime T: type) *const T {
        return @ptrCast(@alignCast(t.data_ptr.?));
    }

    /// Wait `d`; `error.Canceled` when the server shuts down meanwhile (the task then
    /// returns it, after its `defer`s: unsubscribe, disconnect).
    pub fn sleep(t: *const TaskCtx, d: Io.Duration) Io.Cancelable!void {
        var left = d.toNanoseconds();
        while (left > 0) {
            if (t.stopping()) return error.Canceled;
            const step = @min(left, 50 * std.time.ns_per_ms);
            try t.io.sleep(.fromNanoseconds(step), .awake);
            left -= step;
        }
        if (t.stopping()) return error.Canceled;
    }

    /// Whether the server is shutting down: a task blocked elsewhere (a socket read
    /// with a timeout) checks this and returns.
    pub fn stopping(t: *const TaskCtx) bool {
        const s = t.shutdown orelse return false;
        return s.isRequested();
    }

    /// The wall clock, Unix nanoseconds (from `Io`, so simulations control it).
    pub fn now(t: *const TaskCtx) i64 {
        return @intCast(Io.Clock.real.now(t.io).nanoseconds);
    }
};

/// Run `task` until it returns, is canceled or the server shuts down, restarting it
/// after its backoff when it fails.
pub fn supervise(io: Io, gpa: std.mem.Allocator, feed: Feed, shutdown: ?*const Shutdown, task: Task) Io.Cancelable!void {
    var delay_ms: u32 = task.restart.min_ms;
    while (true) {
        var t: TaskCtx = .{
            .io = io,
            .gpa = gpa,
            .name = task.name,
            .feed = feed,
            .shutdown = shutdown,
            .data_ptr = task.data,
            .arena_state = .init(gpa),
        };
        const started = Io.Clock.awake.now(io).nanoseconds;
        const result = task.run(&t);
        t.arena_state.deinit();
        result catch |err| {
            if (err == error.Canceled) return;
            if (shutdown) |s| if (s.isRequested()) return;
            const ran_ms = @divFloor(Io.Clock.awake.now(io).nanoseconds - started, std.time.ns_per_ms);
            if (ran_ms > task.restart.max_ms) delay_ms = task.restart.min_ms;
            log.warn("task {s} failed: {s}; restarting in {d} ms", .{ task.name, @errorName(err), delay_ms });
            var waited: u32 = 0;
            while (waited < delay_ms) : (waited += 50) {
                if (shutdown) |s| if (s.isRequested()) return;
                try io.sleep(.fromMilliseconds(50), .awake);
            }
            delay_ms = @min(delay_ms *| 2, task.restart.max_ms);
            continue;
        };
        return;
    }
}

/// The running tasks of a server.
pub const Tasks = struct {
    group: Io.Group = .init,
    running: std.atomic.Value(usize) = .init(0),

    /// Start every task of `tasks` in this group.
    pub fn start(ts: *Tasks, io: Io, gpa: std.mem.Allocator, feed: Feed, shutdown: ?*const Shutdown, tasks: []const Task) !void {
        for (tasks) |task| {
            _ = ts.running.fetchAdd(1, .acq_rel);
            ts.group.concurrent(io, counted, .{ ts, io, gpa, feed, shutdown, task }) catch |err| {
                _ = ts.running.fetchSub(1, .acq_rel);
                return err;
            };
        }
    }

    fn counted(ts: *Tasks, io: Io, gpa: std.mem.Allocator, feed: Feed, shutdown: ?*const Shutdown, task: Task) Io.Cancelable!void {
        defer _ = ts.running.fetchSub(1, .acq_rel);
        return supervise(io, gpa, feed, shutdown, task);
    }

    /// Give the tasks up to `grace_ns` to return by themselves (they see the shutdown
    /// at their next `sleep` or `stopping` check), then cancel what is left.
    pub fn stop(ts: *Tasks, io: Io, grace_ns: i64) void {
        var waited: i64 = 0;
        while (ts.running.load(.acquire) > 0 and waited < grace_ns) : (waited += 20 * std.time.ns_per_ms) {
            io.sleep(.fromMilliseconds(20), .awake) catch break;
        }
        ts.group.cancel(io);
    }
};

const testing = std.testing;

test "feed: batches commit together, roll back, and publish after commit" {
    var store = try store_mod.Store.open(":memory:");
    defer store.close();
    store.markMemory("quote");
    var hub: live.Hub = .init(testing.io, testing.allocator, .{ .presence = false });
    defer hub.deinit();
    var box: live.Outbox = .{ .io = testing.io, .gpa = testing.allocator };
    defer box.deinit();
    const c = try hub.join("", box.sink());
    defer hub.leave(c);
    try hub.subscribe(c, "quote:A");
    const feed: Feed = .{ .io = testing.io, .gpa = testing.allocator, .store = &store, .hub = &hub };
    {
        var b = try feed.batch();
        defer b.deinit();
        try b.put("quote", "a", "{\"px\":1}");
        try b.publish("quote:A", "A", "{\"px\":1}");
        // Not committed: rolled back, nothing sent.
    }
    try testing.expectEqual(@as(i64, 0), try store.version("quote", "a"));
    {
        var b = try feed.batch();
        defer b.deinit();
        try b.put("quote", "a", "{\"px\":2}");
        try b.put("quote", "b", "{\"px\":3}");
        try b.publish("quote:A", "A", "{\"px\":2}");
        try b.commit();
    }
    try feed.delete("quote", "b");
    try testing.expect(try store.version("quote", "a") > 0);
    try testing.expectEqual(@as(i64, 0), try store.version("quote", "b"));
    const got = box.take();
    defer {
        for (got) |m| testing.allocator.free(m);
        testing.allocator.free(got);
    }
    try testing.expectEqual(@as(usize, 1), got.len);
    try testing.expectEqualStrings("{\"px\":2}", got[0]);
}

const flaky = struct {
    var runs: std.atomic.Value(u32) = .init(0);
    fn run(t: *TaskCtx) anyerror!void {
        const n = runs.fetchAdd(1, .acq_rel);
        if (n < 2) return error.SourceDown;
        try t.feed.put("t", "x", "{}");
    }
};

test "supervise: a failing task restarts with backoff until it returns" {
    // The restarts log warnings; the build runner counts stderr output as a failure.
    testing.log_level = .err;
    var store = try store_mod.Store.open(":memory:");
    defer store.close();
    const feed: Feed = .{ .io = testing.io, .gpa = testing.allocator, .store = &store };
    try supervise(testing.io, testing.allocator, feed, null, .{ .name = "flaky", .run = flaky.run, .restart = .{ .min_ms = 1, .max_ms = 4 } });
    try testing.expectEqual(@as(u32, 3), flaky.runs.load(.acquire));
    try testing.expect(try store.version("t", "x") > 0);
}

const forever = struct {
    var stopped: std.atomic.Value(bool) = .init(false);
    fn run(t: *TaskCtx) anyerror!void {
        defer stopped.store(true, .release);
        while (true) try t.sleep(.fromMilliseconds(10));
    }
};

test "tasks: a shutdown stops a sleeping task within the grace" {
    var store = try store_mod.Store.open(":memory:");
    defer store.close();
    const feed: Feed = .{ .io = testing.io, .gpa = testing.allocator, .store = &store };
    var sd: Shutdown = .{};
    var ts: Tasks = .{};
    try ts.start(testing.io, testing.allocator, feed, &sd, &.{.{ .name = "forever", .run = forever.run }});
    try testing.io.sleep(.fromMilliseconds(30), .awake);
    sd.request();
    ts.stop(testing.io, std.time.ns_per_s);
    try testing.expect(forever.stopped.load(.acquire));
    try testing.expectEqual(@as(usize, 0), ts.running.load(.acquire));
}
