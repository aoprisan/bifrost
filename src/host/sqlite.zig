//! Minimal SQLite binding: just what `host.Store` needs. Declared by hand (no
//! translate-c) against the amalgamation that build.zig compiles in.
//!
//! SQLite does its own file I/O through its VFS, outside `std.Io`; see
//! docs/DECISIONS.md. Use `:memory:` where determinism matters (tests, simulation).

const std = @import("std");
const log = std.log.scoped(.sqlite);

const sqlite3 = opaque {};
const sqlite3_stmt = opaque {};

const SQLITE_OK = 0;
const SQLITE_ROW = 100;
const SQLITE_DONE = 101;
const SQLITE_OPEN_READWRITE = 0x00000002;
const SQLITE_OPEN_CREATE = 0x00000004;
const SQLITE_OPEN_NOMUTEX = 0x00008000;
/// Tells SQLite to copy bound text before `bind` returns.
const SQLITE_TRANSIENT: ?*align(1) const fn (?*anyopaque) callconv(.c) void = @ptrFromInt(std.math.maxInt(usize));

extern fn sqlite3_open_v2(filename: [*:0]const u8, db: *?*sqlite3, flags: c_int, vfs: ?[*:0]const u8) c_int;
extern fn sqlite3_close_v2(db: *sqlite3) c_int;
extern fn sqlite3_errmsg(db: *sqlite3) [*:0]const u8;
extern fn sqlite3_exec(db: *sqlite3, sql: [*:0]const u8, cb: ?*anyopaque, arg: ?*anyopaque, err: ?*[*:0]u8) c_int;
extern fn sqlite3_prepare_v3(db: *sqlite3, sql: [*]const u8, n: c_int, flags: c_uint, stmt: *?*sqlite3_stmt, tail: ?*[*]const u8) c_int;
extern fn sqlite3_sql(stmt: *sqlite3_stmt) ?[*:0]const u8;
extern fn sqlite3_reset(stmt: *sqlite3_stmt) c_int;
extern fn sqlite3_clear_bindings(stmt: *sqlite3_stmt) c_int;
extern fn sqlite3_finalize(stmt: *sqlite3_stmt) c_int;
extern fn sqlite3_step(stmt: *sqlite3_stmt) c_int;
extern fn sqlite3_bind_text(stmt: *sqlite3_stmt, i: c_int, text: [*]const u8, n: c_int, destructor: ?*align(1) const fn (?*anyopaque) callconv(.c) void) c_int;
extern fn sqlite3_bind_int64(stmt: *sqlite3_stmt, i: c_int, v: i64) c_int;
extern fn sqlite3_bind_null(stmt: *sqlite3_stmt, i: c_int) c_int;
extern fn sqlite3_column_int64(stmt: *sqlite3_stmt, i: c_int) i64;
extern fn sqlite3_column_text(stmt: *sqlite3_stmt, i: c_int) ?[*]const u8;
extern fn sqlite3_column_bytes(stmt: *sqlite3_stmt, i: c_int) c_int;
extern fn sqlite3_column_type(stmt: *sqlite3_stmt, i: c_int) c_int;
extern fn sqlite3_changes(db: *sqlite3) c_int;

const SQLITE_NULL = 5;
/// The statement will be kept: SQLite then takes its memory from the heap and not from the
/// connection's small pool.
const SQLITE_PREPARE_PERSISTENT = 0x01;

pub const Error = error{SqliteFailed};

/// Prepared statements of one connection that nobody is using, for `Db.prepare` to hand
/// out again: compiling the SQL of a small write costs more than running it. A statement
/// is out of the cache while it is in use, so the same SQL can be stepped twice at once.
/// SQLite itself compiles a kept statement again when the schema changed.
const Cache = struct {
    slots: [size]Slot = @splat(.{}),
    clock: u64 = 0,

    /// More than the store has statements; an app's queries take the rest, and the one
    /// unused for longest makes room.
    const size = 96;
    const Slot = struct { hash: u64 = 0, stmt: ?*sqlite3_stmt = null, used: u64 = 0 };

    fn take(c: *Cache, sql: []const u8) ?*sqlite3_stmt {
        const hash = std.hash.Wyhash.hash(0, sql);
        for (&c.slots) |*slot| if (slot.stmt) |st| if (slot.hash == hash) {
            if (!std.mem.eql(u8, std.mem.span(sqlite3_sql(st) orelse continue), sql)) continue;
            slot.stmt = null;
            return st;
        };
        return null;
    }

    fn give(c: *Cache, st: *sqlite3_stmt) void {
        // Ends the statement's read of the database and frees the text bound to it.
        _ = sqlite3_reset(st);
        _ = sqlite3_clear_bindings(st);
        const sql = sqlite3_sql(st) orelse return finalize(st);
        var into = &c.slots[0];
        for (&c.slots) |*slot| {
            if (slot.stmt == null) {
                into = slot;
                break;
            }
            if (slot.used < into.used) into = slot;
        }
        if (into.stmt) |old| finalize(old);
        c.clock += 1;
        into.* = .{ .hash = std.hash.Wyhash.hash(0, std.mem.span(sql)), .stmt = st, .used = c.clock };
    }

    fn finalize(st: *sqlite3_stmt) void {
        _ = sqlite3_finalize(st);
    }

    fn clear(c: *Cache) void {
        for (&c.slots) |*slot| if (slot.stmt) |st| finalize(st);
        c.slots = @splat(.{});
    }
};

/// One connection. Not thread-safe: callers serialise access (`Store` holds a mutex).
pub const Db = struct {
    handle: *sqlite3,
    cache: *Cache,

    /// Open (creating if needed) the database at `path`; `":memory:"` for a private
    /// in-memory database.
    pub fn open(path: [:0]const u8) Error!Db {
        var h: ?*sqlite3 = null;
        const rc = sqlite3_open_v2(path.ptr, &h, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_NOMUTEX, null);
        if (rc != SQLITE_OK) {
            if (h) |hh| {
                log.warn("open {s}: {s}", .{ path, sqlite3_errmsg(hh) });
                _ = sqlite3_close_v2(hh);
            }
            return error.SqliteFailed;
        }
        const cache = std.heap.c_allocator.create(Cache) catch {
            _ = sqlite3_close_v2(h.?);
            return error.SqliteFailed;
        };
        cache.* = .{};
        return .{ .handle = h.?, .cache = cache };
    }

    pub fn close(db: Db) void {
        db.cache.clear();
        std.heap.c_allocator.destroy(db.cache);
        _ = sqlite3_close_v2(db.handle);
    }

    /// Run one or more statements that take no parameters and return no rows.
    pub fn exec(db: Db, sql: [:0]const u8) Error!void {
        if (sqlite3_exec(db.handle, sql.ptr, null, null, null) != SQLITE_OK) return db.fail(sql);
    }

    /// One statement, compiled now or kept from an earlier use. `Stmt.deinit` gives it back.
    pub fn prepare(db: Db, sql: []const u8) Error!Stmt {
        if (db.cache.take(sql)) |st| return .{ .db = db, .handle = st };
        var s: ?*sqlite3_stmt = null;
        if (sqlite3_prepare_v3(db.handle, sql.ptr, @intCast(sql.len), SQLITE_PREPARE_PERSISTENT, &s, null) != SQLITE_OK) return db.fail(sql);
        return .{ .db = db, .handle = s.? };
    }

    /// Prepare, bind `args` (a tuple of `[]const u8`, integers or null-able of those),
    /// step to completion.
    pub fn run(db: Db, sql: []const u8, args: anytype) Error!void {
        var st = try db.prepare(sql);
        defer st.deinit();
        try st.bindAll(args);
        while (try st.step()) {}
    }

    /// Rows changed by the last statement.
    pub fn changes(db: Db) usize {
        return @intCast(sqlite3_changes(db.handle));
    }

    fn fail(db: Db, sql: []const u8) Error {
        log.debug("{s} (in: {s})", .{ sqlite3_errmsg(db.handle), sql });
        return error.SqliteFailed;
    }
};

pub const Stmt = struct {
    db: Db,
    handle: *sqlite3_stmt,

    pub fn deinit(st: Stmt) void {
        st.db.cache.give(st.handle);
    }

    pub fn bindAll(st: Stmt, args: anytype) Error!void {
        inline for (args, 1..) |a, i| try st.bind(i, a);
    }

    pub fn bind(st: Stmt, i: usize, v: anytype) Error!void {
        const T = @TypeOf(v);
        const idx: c_int = @intCast(i);
        const rc = switch (@typeInfo(T)) {
            .int, .comptime_int => sqlite3_bind_int64(st.handle, idx, @intCast(v)),
            .bool => sqlite3_bind_int64(st.handle, idx, @intFromBool(v)),
            .null => sqlite3_bind_null(st.handle, idx),
            .optional => if (v) |x| return st.bind(i, x) else sqlite3_bind_null(st.handle, idx),
            else => blk: {
                const s: []const u8 = v;
                break :blk sqlite3_bind_text(st.handle, idx, s.ptr, @intCast(s.len), SQLITE_TRANSIENT);
            },
        };
        if (rc != SQLITE_OK) return st.db.fail("bind");
    }

    /// Advance; true when a row is available.
    pub fn step(st: Stmt) Error!bool {
        return switch (sqlite3_step(st.handle)) {
            SQLITE_ROW => true,
            SQLITE_DONE => false,
            else => st.db.fail("step"),
        };
    }

    pub fn int(st: Stmt, col: usize) i64 {
        return sqlite3_column_int64(st.handle, @intCast(col));
    }

    /// Column text, copied into `gpa`; null for SQL NULL.
    pub fn text(st: Stmt, gpa: std.mem.Allocator, col: usize) error{OutOfMemory}!?[]u8 {
        const c: c_int = @intCast(col);
        if (sqlite3_column_type(st.handle, c) == SQLITE_NULL) return null;
        const n: usize = @intCast(sqlite3_column_bytes(st.handle, c));
        const p = sqlite3_column_text(st.handle, c) orelse return try gpa.dupe(u8, "");
        return try gpa.dupe(u8, p[0..n]);
    }
};

test "sqlite round trip" {
    const testing = std.testing;
    const db = try Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE t (k TEXT PRIMARY KEY, v INTEGER, s TEXT)");
    try db.run("INSERT INTO t VALUES (?, ?, ?)", .{ "a", 7, @as(?[]const u8, null) });
    try db.run("INSERT INTO t VALUES (?, ?, ?)", .{ "b", 8, "hello" });
    try testing.expectEqual(@as(usize, 1), db.changes());

    var st = try db.prepare("SELECT v, s FROM t WHERE k = ?");
    defer st.deinit();
    try st.bindAll(.{"b"});
    try testing.expect(try st.step());
    try testing.expectEqual(@as(i64, 8), st.int(0));
    const s = (try st.text(testing.allocator, 1)).?;
    defer testing.allocator.free(s);
    try testing.expectEqualStrings("hello", s);
    try testing.expect(!try st.step());

    try testing.expectError(error.SqliteFailed, db.exec("NOT SQL"));
}

test "statements are kept: used again, twice at once, after a schema change, and evicted" {
    const testing = std.testing;
    const db = try Db.open(":memory:");
    defer db.close();
    try db.exec("CREATE TABLE t (k INTEGER PRIMARY KEY, s TEXT)");
    for (1..4) |k| try db.run("INSERT INTO t VALUES (?, ?)", .{ k, "x" });
    // A constraint failure does not spoil the statement for the next use.
    try testing.expectError(error.SqliteFailed, db.run("INSERT INTO t VALUES (?, ?)", .{ 3, "x" }));
    try db.run("INSERT INTO t VALUES (?, ?)", .{ 4, "y" });

    const sql = "SELECT k, s FROM t WHERE k >= ? ORDER BY k";
    const first = try db.prepare(sql);
    try first.bindAll(.{2});
    try testing.expect(try first.step());
    {
        const second = try db.prepare(sql);
        defer second.deinit();
        try testing.expect(second.handle != first.handle);
        try second.bindAll(.{4});
        try testing.expect(try second.step());
        try testing.expectEqual(@as(i64, 4), second.int(0));
    }
    try testing.expect(try first.step());
    try testing.expectEqual(@as(i64, 3), first.int(0));
    first.deinit();

    // Kept without its old binding: nothing is >= NULL.
    {
        const again = try db.prepare(sql);
        defer again.deinit();
        try testing.expect(!try again.step());
    }
    try db.exec("ALTER TABLE t ADD COLUMN more TEXT DEFAULT 'm'; CREATE INDEX by_s ON t (s);");
    {
        const after = try db.prepare("SELECT more FROM t WHERE s = ?");
        defer after.deinit();
        try after.bindAll(.{"y"});
        try testing.expect(try after.step());
    }
    // An idle statement does not keep a table from being dropped.
    try db.exec("DROP INDEX by_s");
    var buf: [64]u8 = undefined;
    for (0..Cache.size * 2) |i| try db.run(try std.fmt.bufPrint(&buf, "UPDATE t SET s = 'z' WHERE k = {d}", .{i}), .{});
    try db.run("INSERT INTO t (k, s) VALUES (?, ?)", .{ 99, "last" });
    try testing.expectEqual(@as(usize, 1), db.changes());
}
