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
extern fn sqlite3_prepare_v2(db: *sqlite3, sql: [*]const u8, n: c_int, stmt: *?*sqlite3_stmt, tail: ?*[*]const u8) c_int;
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

pub const Error = error{SqliteFailed};

/// One connection. Not thread-safe: callers serialise access (`Store` holds a mutex).
pub const Db = struct {
    handle: *sqlite3,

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
        return .{ .handle = h.? };
    }

    pub fn close(db: Db) void {
        _ = sqlite3_close_v2(db.handle);
    }

    /// Run one or more statements that take no parameters and return no rows.
    pub fn exec(db: Db, sql: [:0]const u8) Error!void {
        if (sqlite3_exec(db.handle, sql.ptr, null, null, null) != SQLITE_OK) return db.fail(sql);
    }

    pub fn prepare(db: Db, sql: []const u8) Error!Stmt {
        var s: ?*sqlite3_stmt = null;
        if (sqlite3_prepare_v2(db.handle, sql.ptr, @intCast(sql.len), &s, null) != SQLITE_OK) return db.fail(sql);
        return .{ .db = db, .handle = s.? };
    }

    /// Prepare, bind `args` (a tuple of `[]const u8`, integers or null-able of those),
    /// step to completion, finalize.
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
        _ = sqlite3_finalize(st.handle);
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
