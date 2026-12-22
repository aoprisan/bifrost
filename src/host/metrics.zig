//! Metrics in the Prometheus text format, served at `ServeOptions.metrics.path`.
//!
//! Kept in memory since the start. Labels only take values the app declares (its ops and
//! outside services), so callers cannot make the page grow.

const std = @import("std");
const root = @import("root.zig");
const Store = @import("store.zig").Store;

/// `ServeOptions.metrics`.
pub const Options = struct {
    path: []const u8 = "/metrics",
    /// Require `Authorization: Bearer <token>`. Null: whoever reaches the port may read
    /// which ops exist and how often they are called.
    token: ?[]const u8 = null,

    /// Whether `header` (the Authorization header) carries the token.
    pub fn allows(o: Options, header: ?[]const u8) bool {
        const want = o.token orelse return true;
        const h = header orelse return false;
        if (!std.ascii.startsWithIgnoreCase(h, "bearer ")) return false;
        const Sha = std.crypto.hash.sha2.Sha256;
        var a: [Sha.digest_length]u8 = undefined;
        var b: [Sha.digest_length]u8 = undefined;
        Sha.hash(want, &a, .{});
        Sha.hash(std.mem.trim(u8, h["bearer ".len..], " "), &b, .{});
        return std.crypto.timing_safe.eql([Sha.digest_length]u8, a, b);
    }
};

const bounds_ms = [_]u32{ 1, 5, 25, 100, 500, 2500, 10_000, 60_000 };

const Histogram = struct {
    buckets: [bounds_ms.len + 1]u64 = @splat(0),
    sum_ns: u64 = 0,

    fn add(h: *Histogram, ns_in: i96) void {
        const ns: u64 = @intCast(std.math.clamp(ns_in, 0, std.math.maxInt(i64)));
        h.sum_ns +|= ns;
        for (bounds_ms, 0..) |b, i| if (ns <= @as(u64, b) * std.time.ns_per_ms) {
            h.buckets[i] += 1;
            return;
        };
        h.buckets[bounds_ms.len] += 1;
    }

    /// `label`: `name="value"` or "".
    fn write(h: *const Histogram, w: *std.Io.Writer, name: []const u8, label: []const u8) !void {
        const comma: []const u8 = if (label.len > 0) "," else "";
        var n: u64 = 0;
        for (h.buckets, 0..) |b, i| {
            n += b;
            if (i < bounds_ms.len)
                try w.print("{s}_bucket{{{s}{s}le=\"{d}\"}} {d}\n", .{ name, label, comma, @as(f64, @floatFromInt(bounds_ms[i])) / 1000, n })
            else
                try w.print("{s}_bucket{{{s}{s}le=\"+Inf\"}} {d}\n", .{ name, label, comma, n });
        }
        const open: []const u8 = if (label.len > 0) "{" else "";
        const close: []const u8 = if (label.len > 0) "}" else "";
        try w.print("{s}_sum{s}{s}{s} {d}\n", .{ name, open, label, close, @as(f64, @floatFromInt(h.sum_ns)) / std.time.ns_per_s });
        try w.print("{s}_count{s}{s}{s} {d}\n", .{ name, open, label, close, n });
    }
};

pub const Mode = enum { live, plan, commit, job };
const class_names = [_][]const u8{ "2xx", "4xx", "5xx" };

const Op = struct {
    calls: [@typeInfo(Mode).@"enum".field_names.len][class_names.len]u64 = @splat(@splat(0)),
    time: Histogram = .{},
};

const Service = struct { name: []const u8, ok: u64 = 0, failed: u64 = 0, time: Histogram = .{} };

pub const Metrics = struct {
    gpa: std.mem.Allocator,
    routes: []const root.Route,
    started_s: i64,
    mutex: std.Io.Mutex = .init,
    ops: []Op,
    services: std.ArrayList(Service) = .empty,
    lock_wait: Histogram = .{},
    lock_hold: Histogram = .{},
    /// Since when the call that has the store lock holds it. The store lock guards it.
    held_from: ?i96 = null,
    /// HTTP answers by status.
    http: [600]u64 = @splat(0),

    pub fn init(io: std.Io, gpa: std.mem.Allocator, routes: []const root.Route) !Metrics {
        const ops = try gpa.alloc(Op, routes.len);
        @memset(ops, .{});
        return .{ .gpa = gpa, .routes = routes, .ops = ops, .started_s = @intCast(@divFloor(std.Io.Clock.real.now(io).nanoseconds, std.time.ns_per_s)) };
    }

    pub fn deinit(m: *Metrics) void {
        for (m.services.items) |s| m.gpa.free(s.name);
        m.services.deinit(m.gpa);
        m.gpa.free(m.ops);
    }

    pub fn call(m: *Metrics, io: std.Io, op: []const u8, mode: Mode, status: u16, ns: i96) void {
        const i = for (m.routes, 0..) |r, i| {
            if (std.mem.eql(u8, r.name, op)) break i;
        } else return;
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        m.ops[i].calls[@backingInt(mode)][if (status < 400) 0 else if (status < 500) 1 else 2] += 1;
        m.ops[i].time.add(ns);
    }

    pub fn waited(m: *Metrics, io: std.Io, ns: i96) void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        m.lock_wait.add(ns);
    }

    pub fn held(m: *Metrics, io: std.Io, ns: i96) void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        m.lock_hold.add(ns);
    }

    pub fn answered(m: *Metrics, io: std.Io, status: u16) void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        if (status < m.http.len) m.http[status] += 1;
    }

    pub fn outside(m: *Metrics, io: std.Io, service: []const u8, ok: bool, ns: i96) void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        const s = for (m.services.items) |*s| {
            if (std.mem.eql(u8, s.name, service)) break s;
        } else blk: {
            const name = m.gpa.dupe(u8, service) catch return;
            m.services.append(m.gpa, .{ .name = name }) catch return m.gpa.free(name);
            break :blk &m.services.items[m.services.items.len - 1];
        };
        if (ok) s.ok += 1 else s.failed += 1;
        s.time.add(ns);
    }

    /// The page. `state` was read from the store before, so a scrape holds no two locks.
    pub fn write(m: *Metrics, io: std.Io, w: *std.Io.Writer, state: State, live: ?usize) !void {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        try head(w, "bifrost_start_time_seconds", "gauge", "When this process started, in Unix time.");
        try w.print("bifrost_start_time_seconds {d}\n", .{m.started_s});
        try head(w, "bifrost_http_responses_total", "counter", "HTTP answers by status.");
        for (m.http, 0..) |n, s| if (n > 0) try w.print("bifrost_http_responses_total{{status=\"{d}\"}} {d}\n", .{ s, n });
        try head(w, "bifrost_calls_total", "counter", "Operation calls by mode and status class; mode job is a job's run.");
        for (m.ops, m.routes) |o, r| for (o.calls, 0..) |by, mode| for (by, class_names) |n, c| if (n > 0)
            try w.print("bifrost_calls_total{{op=\"{s}\",mode=\"{s}\",status=\"{s}\"}} {d}\n", .{ r.name, @tagName(@as(Mode, @fromBackingInt(@intCast(mode)))), c, n });
        try head(w, "bifrost_call_seconds", "histogram", "Time of operation calls, waiting and outside calls included.");
        for (m.ops, m.routes) |o, r| {
            for (o.time.buckets) |b| {
                if (b > 0) break;
            } else continue;
            var buf: [256]u8 = undefined;
            try o.time.write(w, "bifrost_call_seconds", std.fmt.bufPrint(&buf, "op=\"{s}\"", .{r.name}) catch continue);
        }
        try head(w, "bifrost_store_wait_seconds", "histogram", "Time calls waited for the store lock.");
        try m.lock_wait.write(w, "bifrost_store_wait_seconds", "");
        try head(w, "bifrost_store_hold_seconds", "histogram", "Time calls and jobs held the store lock at a stretch, outside calls excluded.");
        try m.lock_hold.write(w, "bifrost_store_hold_seconds", "");
        try head(w, "bifrost_outside_calls_total", "counter", "Calls to outside services by outcome.");
        for (m.services.items) |s| try w.print("bifrost_outside_calls_total{{service=\"{s}\",outcome=\"ok\"}} {d}\nbifrost_outside_calls_total{{service=\"{s}\",outcome=\"failed\"}} {d}\n", .{ s.name, s.ok, s.name, s.failed });
        try head(w, "bifrost_outside_call_seconds", "histogram", "Time outside services took to answer.");
        for (m.services.items) |s| {
            var buf: [256]u8 = undefined;
            try s.time.write(w, "bifrost_outside_call_seconds", std.fmt.bufPrint(&buf, "service=\"{s}\"", .{s.name}) catch continue);
        }
        try head(w, "bifrost_jobs", "gauge", "Jobs waiting and running.");
        try w.print("bifrost_jobs{{status=\"queued\"}} {d}\nbifrost_jobs{{status=\"running\"}} {d}\n", .{ state.queued, state.running });
        try head(w, "bifrost_oldest_queued_job_seconds", "gauge", "How long the oldest queued job has waited.");
        try w.print("bifrost_oldest_queued_job_seconds {d}\n", .{state.oldest_queued_s});
        try head(w, "bifrost_approvals_pending", "gauge", "Calls waiting for a human.");
        try w.print("bifrost_approvals_pending {d}\n", .{state.approvals});
        try head(w, "bifrost_database_bytes", "gauge", "Size of the database without its write-ahead log.");
        try w.print("bifrost_database_bytes {d}\n", .{state.bytes});
        if (live) |n| {
            try head(w, "bifrost_live_connections", "gauge", "Open connections on the live channel.");
            try w.print("bifrost_live_connections {d}\n", .{n});
        }
    }

    fn head(w: *std.Io.Writer, name: []const u8, kind: []const u8, help: []const u8) !void {
        try w.print("# HELP {s} {s}\n# TYPE {s} {s}\n", .{ name, help, name, kind });
    }
};

/// What the page shows of the store.
pub const State = struct {
    queued: i64 = 0,
    running: i64 = 0,
    oldest_queued_s: i64 = 0,
    approvals: i64 = 0,
    bytes: i64 = 0,

    /// Call it with the store lock held.
    pub fn read(s: *Store, now_ns: i64) !State {
        var st = s.db.prepare(
            \\SELECT (SELECT count(*) FROM jobs WHERE status = 'queued'), (SELECT count(*) FROM jobs WHERE status = 'running'),
            \\ (SELECT min(created_ns) FROM jobs WHERE status = 'queued'),
            \\ (SELECT count(*) FROM approvals WHERE status = 'pending' AND expires_ns > ?),
            \\ (SELECT page_count FROM pragma_page_count) * (SELECT page_size FROM pragma_page_size)
        ) catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{now_ns}) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return error.StoreFailed;
        const queued = st.int(0);
        return .{
            .queued = queued,
            .running = st.int(1),
            .oldest_queued_s = if (queued > 0) @max(0, @divFloor(now_ns - st.int(2), std.time.ns_per_s)) else 0,
            .approvals = st.int(3),
            .bytes = st.int(4),
        };
    }
};

test "metrics: buckets, unknown ops, tokens" {
    const io = std.testing.io;
    const routes = [_]root.Route{.{ .name = "a.b", .call = undefined }};
    var m = try Metrics.init(io, std.testing.allocator, &routes);
    defer m.deinit();
    m.call(io, "a.b", .live, 200, 3 * std.time.ns_per_ms);
    m.call(io, "a.b", .plan, 422, 90 * std.time.ns_per_s);
    m.call(io, "made.up", .live, 404, 1);
    m.outside(io, "mail", false, std.time.ns_per_s);
    var aw: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer aw.deinit();
    try m.write(io, &aw.writer, .{}, 2);
    const page = aw.written();
    for ([_][]const u8{
        "bifrost_calls_total{op=\"a.b\",mode=\"live\",status=\"2xx\"} 1\n",
        "bifrost_calls_total{op=\"a.b\",mode=\"plan\",status=\"4xx\"} 1\n",
        "bifrost_call_seconds_bucket{op=\"a.b\",le=\"0.001\"} 0\n",
        "bifrost_call_seconds_bucket{op=\"a.b\",le=\"0.005\"} 1\n",
        "bifrost_call_seconds_bucket{op=\"a.b\",le=\"60\"} 1\n",
        "bifrost_call_seconds_bucket{op=\"a.b\",le=\"+Inf\"} 2\n",
        "bifrost_call_seconds_sum{op=\"a.b\"} 90.003\n",
        "bifrost_store_wait_seconds_count 0\n",
        "bifrost_outside_calls_total{service=\"mail\",outcome=\"failed\"} 1\n",
        "bifrost_live_connections 2\n",
    }) |line| if (std.mem.indexOf(u8, page, line) == null) {
        std.debug.print("no {s} in\n{s}", .{ line, page });
        return error.TestUnexpectedResult;
    };
    try std.testing.expect(std.mem.indexOf(u8, page, "made.up") == null);

    const o: Options = .{ .token = "s3cret" };
    try std.testing.expect(o.allows("Bearer s3cret"));
    try std.testing.expect(!o.allows("Bearer s3cre"));
    try std.testing.expect(!o.allows("s3cret"));
    try std.testing.expect(!o.allows(null));
    try std.testing.expect((Options{}).allows(null));
}
