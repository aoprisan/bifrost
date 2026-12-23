//! The record store, per-call transactions (`Tx`), plans and idempotency records,
//! all in one SQLite database.
//!
//! Records are JSON documents keyed by (table, id). Every change stamps the record with
//! a fresh store-wide version, so a plan can detect any change to what it read (even a
//! delete followed by a re-create) and commit can answer `plan_stale`.

const std = @import("std");
const sqlite = @import("sqlite.zig");
const root = @import("root.zig");
const queries = @import("query.zig");
const claims_mod = @import("claims.zig");
const live_mod = @import("live.zig");
const flush = @import("flush.zig");

pub const Error = error{ StoreFailed, OutOfMemory };

const schema =
    \\CREATE TABLE IF NOT EXISTS records (
    \\  tbl TEXT NOT NULL, id TEXT NOT NULL, version INTEGER NOT NULL, body TEXT NOT NULL,
    \\  PRIMARY KEY (tbl, id)) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS meta (k TEXT PRIMARY KEY, v INTEGER NOT NULL) WITHOUT ROWID;
    \\INSERT OR IGNORE INTO meta VALUES ('version', 0);
    \\CREATE TABLE IF NOT EXISTS plans (
    \\  token TEXT PRIMARY KEY, op TEXT NOT NULL, idem_key TEXT NOT NULL, input_hash TEXT NOT NULL,
    \\  reads TEXT NOT NULL, writes TEXT NOT NULL, data TEXT NOT NULL,
    \\  expires_ns INTEGER NOT NULL, used INTEGER NOT NULL DEFAULT 0, input TEXT NOT NULL DEFAULT '');
    \\CREATE TABLE IF NOT EXISTS traces (seq INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, body TEXT NOT NULL,
    \\  replay TEXT NOT NULL DEFAULT '', owner TEXT NOT NULL DEFAULT '');
    \\CREATE TABLE IF NOT EXISTS idempotency (
    \\  op TEXT NOT NULL, idem_key TEXT NOT NULL, input_hash TEXT NOT NULL,
    \\  status INTEGER NOT NULL, response TEXT NOT NULL, created_ns INTEGER NOT NULL DEFAULT 0,
    \\  PRIMARY KEY (op, idem_key)) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS approvals (
    \\  id TEXT PRIMARY KEY, op TEXT NOT NULL, idem_key TEXT NOT NULL, input TEXT NOT NULL,
    \\  effects TEXT NOT NULL, status TEXT NOT NULL, requested_ns INTEGER NOT NULL,
    \\  expires_ns INTEGER NOT NULL, decided_ns INTEGER NOT NULL DEFAULT 0, reason TEXT,
    \\  trace TEXT NOT NULL, response TEXT, owner TEXT NOT NULL DEFAULT '') WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS approvals_by_key ON approvals (op, idem_key);
    \\CREATE INDEX IF NOT EXISTS approvals_by_status ON approvals (status, decided_ns);
    \\CREATE TABLE IF NOT EXISTS jobs (
    \\  id TEXT PRIMARY KEY, op TEXT NOT NULL, idem_key TEXT NOT NULL, input TEXT NOT NULL,
    \\  input_hash TEXT NOT NULL, commit_token TEXT, status TEXT NOT NULL,
    \\  created_ns INTEGER NOT NULL, updated_ns INTEGER NOT NULL, trace TEXT NOT NULL,
    \\  response TEXT, response_status INTEGER NOT NULL DEFAULT 0,
    \\  owner TEXT NOT NULL DEFAULT '', starts INTEGER NOT NULL DEFAULT 0) WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS jobs_by_key ON jobs (op, idem_key);
    \\CREATE INDEX IF NOT EXISTS jobs_by_token ON jobs (commit_token);
    \\CREATE INDEX IF NOT EXISTS jobs_by_status ON jobs (status, created_ns);
    \\CREATE TABLE IF NOT EXISTS migrations (seq INTEGER PRIMARY KEY, name TEXT NOT NULL UNIQUE, applied_ns INTEGER NOT NULL);
    \\CREATE TABLE IF NOT EXISTS held (
    \\  op TEXT NOT NULL, idem_key TEXT NOT NULL, items TEXT NOT NULL, created_ns INTEGER NOT NULL,
    \\  PRIMARY KEY (op, idem_key)) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS budgets (
    \\  caller TEXT PRIMARY KEY, window_start_ns INTEGER NOT NULL, used INTEGER NOT NULL) WITHOUT ROWID;
    \\CREATE TABLE IF NOT EXISTS credentials (
    \\  hash TEXT PRIMARY KEY, subject TEXT NOT NULL, created_ns INTEGER NOT NULL, seen_ns INTEGER NOT NULL) WITHOUT ROWID;
    \\CREATE INDEX IF NOT EXISTS credentials_by_subject ON credentials (subject);
    \\CREATE INDEX IF NOT EXISTS credentials_by_seen ON credentials (seen_ns);
;

/// Memory tables (`Store.markMemory`): the same `records` shape in an attached
/// in-memory database.
const memory_schema =
    \\ATTACH DATABASE ':memory:' AS mem;
    \\CREATE TABLE IF NOT EXISTS mem.records (
    \\  tbl TEXT NOT NULL, id TEXT NOT NULL, version INTEGER NOT NULL, body TEXT NOT NULL,
    \\  PRIMARY KEY (tbl, id)) WITHOUT ROWID;
;

/// `query` with its `records` table read from the memory database.
fn memSql(comptime query: []const u8) []const u8 {
    comptime {
        const needle = " records";
        const i = std.mem.indexOf(u8, query, needle) orelse @compileError("no records table in: " ++ query);
        return query[0..i] ++ " mem.records" ++ query[i + needle.len ..];
    }
}

/// Indexes on columns that an older database only gets from `added_columns`.
const later_indexes =
    \\CREATE INDEX IF NOT EXISTS idempotency_by_age ON idempotency (created_ns);
    \\CREATE INDEX IF NOT EXISTS plans_by_expiry ON plans (expires_ns);
    \\CREATE INDEX IF NOT EXISTS approvals_by_age ON approvals (max(expires_ns, decided_ns));
    \\CREATE INDEX IF NOT EXISTS jobs_by_age ON jobs (updated_ns);
;

/// Columns added after a table first shipped: a database made by an older version
/// gets them on open. Each is added only when missing, so a fresh database logs nothing.
const added_columns = [_]struct { table: []const u8, column: []const u8, sql: [:0]const u8 }{
    .{ .table = "plans", .column = "input", .sql = "ALTER TABLE plans ADD COLUMN input TEXT NOT NULL DEFAULT ''" },
    .{ .table = "traces", .column = "replay", .sql = "ALTER TABLE traces ADD COLUMN replay TEXT NOT NULL DEFAULT ''" },
    .{ .table = "plans", .column = "externals", .sql = "ALTER TABLE plans ADD COLUMN externals TEXT NOT NULL DEFAULT '[]'" },
    .{ .table = "traces", .column = "owner", .sql = "ALTER TABLE traces ADD COLUMN owner TEXT NOT NULL DEFAULT ''" },
    .{ .table = "approvals", .column = "owner", .sql = "ALTER TABLE approvals ADD COLUMN owner TEXT NOT NULL DEFAULT ''" },
    .{ .table = "idempotency", .column = "created_ns", .sql = "ALTER TABLE idempotency ADD COLUMN created_ns INTEGER NOT NULL DEFAULT 0" },
    .{ .table = "jobs", .column = "owner", .sql = "ALTER TABLE jobs ADD COLUMN owner TEXT NOT NULL DEFAULT ''" },
    .{ .table = "jobs", .column = "starts", .sql = "ALTER TABLE jobs ADD COLUMN starts INTEGER NOT NULL DEFAULT 0" },
};

fn hasColumn(db: sqlite.Db, table: []const u8, column: []const u8) sqlite.Error!bool {
    const st = try db.prepare("SELECT 1 FROM pragma_table_info(?1) WHERE name = ?2");
    defer st.deinit();
    try st.bindAll(.{ table, column });
    return st.step();
}

test "hasColumn: added columns are present on a fresh database" {
    var s = try Store.open(":memory:");
    defer s.close();
    for (added_columns) |c| try std.testing.expect(try hasColumn(s.db, c.table, c.column));
    try std.testing.expect(!try hasColumn(s.db, "plans", "no_such_column"));
}

/// The connections of `Store.openReaders`. `free[0..free_len]` are not in use.
const Readers = struct {
    gpa: std.mem.Allocator = undefined,
    all: []Store = &.{},
    free: []*Store = &.{},
    free_len: usize = 0,
    mutex: std.Io.Mutex = .init,
    freed: std.Io.Condition = .init,
};

/// The application's database. Calls are serialised by `mutex`: one request runs its
/// handler inside one SQLite transaction at a time, except calls that only read (`openReaders`). A live call releases it while an
/// outside service answers, and holds `claims` instead.
pub const Store = struct {
    db: sqlite.Db,
    mutex: std.Io.Mutex = .init,
    claims: claims_mod.Claims = .{},
    /// Jobs being run, readable without `mutex`.
    running: Running = .{},
    /// The server is shutting down, or one of its tasks was canceled: start no more jobs
    /// and close connections. `error.Canceled` is delivered to a task only once, so whoever
    /// takes it sets this for the rest. `host.serve` clears it.
    stopping: std.atomic.Value(bool) = .init(false),
    /// `ServeOptions.durable_writes`.
    durable: bool = true,
    /// What `sync` last asked of SQLite.
    syncing: bool = false,
    /// Shares disk syncs between calls (`openFlusher`).
    flusher: flush.Flusher = .{},
    /// Tables kept in memory (`markMemory`): in the attached in-memory database `mem`,
    /// never written to disk, empty after a restart.
    memory: [max_memory_tables][]const u8 = undefined,
    memory_len: usize = 0,
    /// The version counter of memory records: they change often (a feed's ticks) and
    /// must not write the disk's counter. Starts far above the disk counter at open.
    mem_version: i64 = 0,
    /// Connections for calls that only read (`openReaders`).
    readers: Readers = .{},
    /// For a reader: the store it reads the database of. It has no memory tables.
    main: ?*Store = null,
    /// For a reader: the running call named a record type this reader does not know yet
    /// (its indexes, or that it lives in memory). It must run on `main`, which learns them.
    unfamiliar: bool = false,
    /// Changes whenever what readers copy of the store does (`Readers.acquire`).
    layout: std.atomic.Value(u32) = .init(1),

    /// How many migrations the database had when this process opened or migrated it.
    migrations: i64 = 0,

    /// Indexes tables declare (`declareIndexes`), and whether `buildIndexes` has work.
    indexed: [max_indexed_tables]TableIndexes = undefined,
    indexed_len: usize = 0,
    index_work: std.atomic.Value(bool) = .init(false),

    pub const max_memory_tables = 32;
    pub const max_indexed_tables = 128;
    const TableIndexes = struct { table: []const u8, indexes: []const queries.Index, built: bool = false };

    /// Open or create the database at `path` (`":memory:"` for tests) and its tables.
    pub fn open(path: [:0]const u8) Error!Store {
        const db = sqlite.Db.open(path) catch return error.StoreFailed;
        errdefer db.close();
        db.exec("PRAGMA busy_timeout = 5000; PRAGMA journal_mode = WAL; PRAGMA synchronous = FULL;") catch return error.StoreFailed;
        db.exec(schema) catch return error.StoreFailed;
        for (added_columns) |c| {
            const has = hasColumn(db, c.table, c.column) catch return error.StoreFailed;
            if (!has) db.exec(c.sql) catch return error.StoreFailed;
        }
        db.exec(later_indexes) catch return error.StoreFailed;
        db.exec(memory_schema) catch return error.StoreFailed;
        var s: Store = .{ .db = db, .syncing = true };
        s.mem_version = (try s.diskVersion()) + (1 << 40);
        s.migrations = try s.migrationCount();
        return s;
    }

    pub fn migrationCount(s: *Store) Error!i64 {
        var st = s.db.prepare("SELECT count(*) FROM migrations") catch return error.StoreFailed;
        defer st.deinit();
        _ = st.step() catch return error.StoreFailed;
        return st.int(0);
    }

    fn diskVersion(s: *Store) Error!i64 {
        var st = s.db.prepare("SELECT v FROM meta WHERE k = 'version'") catch return error.StoreFailed;
        defer st.deinit();
        _ = st.step() catch return error.StoreFailed;
        return st.int(0);
    }

    /// Keep `table` in memory from now on (a record type declared `durability =
    /// .memory`, or `ServeOptions.memory_tables`). `table` must outlive the store.
    /// Call it before the table is first written; marking twice is harmless.
    pub fn markMemory(s: *Store, table: []const u8) void {
        if (s.isMemory(table)) return;
        if (s.main != null) {
            s.unfamiliar = true;
            return;
        }
        defer _ = s.layout.fetchAdd(1, .release);
        if (s.memory_len == max_memory_tables) {
            std.log.scoped(.bifrost).err("more than {d} memory tables; \"{s}\" stays on disk", .{ max_memory_tables, table });
            return;
        }
        s.memory[s.memory_len] = table;
        s.memory_len += 1;
    }

    /// Say which indexes `table` has (all of them: others it had are dropped). `table`
    /// and `indexes` must outlive the store. `buildIndexes` creates them; until then
    /// queries scan. Only the first declaration of a table counts, so declaring again
    /// is cheap. Call it with the store lock held.
    pub fn declareIndexes(s: *Store, table: []const u8, indexes: []const queries.Index) void {
        for (s.indexed[0..s.indexed_len]) |t| if (std.mem.eql(u8, t.table, table)) return;
        if (s.indexed_len == max_indexed_tables) return;
        if (s.main != null) {
            s.unfamiliar = true;
            return;
        }
        defer _ = s.layout.fetchAdd(1, .release);
        for (indexes) |ix| for (ix) |f| if (!queries.validName(f) or !queries.validName(table)) {
            std.log.scoped(.bifrost).err("table \"{s}\" cannot be indexed by \"{s}\": a name with quotes, backslashes or control characters", .{ table, f });
            return;
        };
        s.indexed[s.indexed_len] = .{ .table = table, .indexes = indexes };
        s.indexed_len += 1;
        s.index_work.store(true, .release);
    }

    /// Create the declared indexes of one table that lacks them, and drop indexes the
    /// table no longer declares. Returns whether there may be more tables to do. On a
    /// big table this takes seconds, once: indexes are kept in the database. The
    /// transports' worker calls it; call it with the store lock held and no transaction.
    pub fn buildIndexes(s: *Store, arena: std.mem.Allocator) Error!bool {
        for (s.indexed[0..s.indexed_len]) |*t| if (!t.built) {
            // Marked first: one that fails is not tried again, and its queries scan.
            t.built = true;
            defer _ = s.layout.fetchAdd(1, .release);
            errdefer t.indexes = &.{};
            const schema_name: []const u8 = if (s.isMemory(t.table)) "mem" else "main";
            try s.begin();
            errdefer s.rollback();
            for (t.indexes) |ix| s.db.exec(try queries.createIndex(arena, schema_name, t.table, ix)) catch return error.StoreFailed;
            for (try s.indexNames(arena, schema_name, t.table)) |name| {
                const wanted = for (t.indexes) |ix| {
                    if (std.mem.eql(u8, name, try queries.indexName(arena, t.table, ix))) break true;
                } else false;
                if (!wanted) s.db.exec(try std.fmt.allocPrintSentinel(arena, "DROP INDEX {s}.\"{s}\"", .{ schema_name, name }, 0)) catch return error.StoreFailed;
            }
            try s.commit();
            return true;
        };
        s.index_work.store(false, .release);
        return false;
    }

    fn indexNames(s: *Store, arena: std.mem.Allocator, schema_name: []const u8, table: []const u8) Error![]const []const u8 {
        const prefix = try queries.indexPrefix(arena, table);
        var st = s.db.prepare(try std.fmt.allocPrint(arena, "SELECT name FROM {s}.sqlite_master WHERE type = 'index' AND substr(name, 1, length(?1)) = ?1", .{schema_name})) catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{prefix}) catch return error.StoreFailed;
        var out: std.ArrayList([]const u8) = .empty;
        while (st.step() catch return error.StoreFailed) try out.append(arena, (try st.text(arena, 0)).?);
        return out.items;
    }

    /// The index `sel` runs on, by name; null for a scan by id.
    fn indexFor(s: *const Store, arena: std.mem.Allocator, table: []const u8, sel: queries.Select) Error!?[]const u8 {
        for (s.indexed[0..s.indexed_len]) |t| if (t.built and std.mem.eql(u8, t.table, table)) {
            const i = queries.chooseIndex(t.indexes, sel) orelse return null;
            return try queries.indexName(arena, table, t.indexes[i]);
        };
        return null;
    }

    /// The records `sel` selects after its cursor, at most `sel.limit`.
    fn select(s: *Store, arena: std.mem.Allocator, table: []const u8, sel: queries.Select) queries.Error![]const Listed {
        const cursor: ?queries.Cursor = if (sel.after) |a| try queries.Cursor.decode(arena, sel, a) else null;
        const index = try s.indexFor(arena, table, sel);
        var out: std.ArrayList(Listed) = .empty;
        for (queries.parts(sel, cursor)) |part| {
            if (out.items.len >= sel.limit) break;
            const from = if (s.isMemory(table)) "mem.records" else "records";
            const left = sel.limit - out.items.len;
            const st, var row = first(s.db, try queries.statement(arena, from, table, index, sel, part, cursor), left) catch |err| blk: {
                if (index == null) return err;
                // Another process on this database may have dropped the index.
                break :blk try first(s.db, try queries.statement(arena, from, table, null, sel, part, cursor), left);
            };
            defer st.deinit();
            while (row) : (row = st.step() catch return error.StoreFailed) try out.append(arena, .{
                .id = (try st.text(arena, 0)) orelse "",
                .version = st.int(1),
                .record = (try st.text(arena, 2)) orelse "",
            });
        }
        return out.items;
    }

    /// `q` at its first row, or past its end (false). An index that is gone shows when a
    /// kept statement is first stepped, and not when it is prepared.
    fn first(db: sqlite.Db, q: queries.Statement, limit: usize) Error!struct { sqlite.Stmt, bool } {
        const st = db.prepare(q.sql) catch return error.StoreFailed;
        errdefer st.deinit();
        for (q.args, 1..) |a, i| st.bind(i, a) catch return error.StoreFailed;
        st.bind(q.args.len + 1, limit) catch return error.StoreFailed;
        return .{ st, st.step() catch return error.StoreFailed };
    }

    /// Whether `table` is kept in memory (`markMemory`).
    pub fn isMemory(s: *const Store, table: []const u8) bool {
        for (s.memory[0..s.memory_len]) |t| if (std.mem.eql(u8, t, table)) return true;
        return false;
    }

    /// `closeFlusher` first, when it was opened.
    pub fn close(s: *Store) void {
        s.closeReaders();
        s.db.close();
    }

    /// Open `n` connections on which calls that only read run without the store lock,
    /// beside the call that holds it and each other. Such a call sees the database as of
    /// its first read: every call that was answered before it started, and nothing half
    /// done. Does nothing for a database in memory, which no second connection can see.
    /// The store must not move afterwards. `close` closes them.
    pub fn openReaders(s: *Store, gpa: std.mem.Allocator, n: usize) Error!void {
        if (n == 0 or s.readers.all.len > 0) return;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const path = try s.filePath(arena_state.allocator());
        if (path.len == 0) return;
        const zpath = try arena_state.allocator().dupeSentinel(u8, path, 0);
        const all = try gpa.alloc(Store, n);
        errdefer gpa.free(all);
        const free = try gpa.alloc(*Store, n);
        errdefer gpa.free(free);
        var opened: usize = 0;
        errdefer for (all[0..opened]) |*r| r.db.close();
        for (all, free) |*r, *f| {
            const db = sqlite.Db.open(zpath) catch return error.StoreFailed;
            r.* = .{ .db = db, .main = s, .layout = .init(0) };
            opened += 1;
            db.exec("PRAGMA busy_timeout = 5000; PRAGMA query_only = ON;") catch return error.StoreFailed;
            f.* = r;
        }
        s.readers = .{ .gpa = gpa, .all = all, .free = free, .free_len = n };
    }

    pub fn closeReaders(s: *Store) void {
        if (s.readers.all.len == 0) return;
        for (s.readers.all) |*r| r.db.close();
        s.readers.gpa.free(s.readers.free);
        s.readers.gpa.free(s.readers.all);
        s.readers = .{};
    }

    /// Borrow a reader, waiting while all are in use; null when there are none. Call it
    /// without the store lock. Give it back with `releaseReader`.
    pub fn acquireReader(s: *Store, io: std.Io) ?*Store {
        const p = &s.readers;
        if (p.all.len == 0) return null;
        p.mutex.lockUncancelable(io);
        while (p.free_len == 0) p.freed.waitUncancelable(io, &p.mutex);
        p.free_len -= 1;
        const r = p.free[p.free_len];
        p.mutex.unlock(io);
        r.unfamiliar = false;
        if (r.layout.load(.monotonic) != s.layout.load(.acquire)) {
            s.mutex.lockUncancelable(io);
            defer s.mutex.unlock(io);
            r.memory = s.memory;
            r.memory_len = s.memory_len;
            r.indexed = s.indexed;
            r.indexed_len = s.indexed_len;
            r.migrations = s.migrations;
            r.layout.store(s.layout.load(.monotonic), .monotonic);
        }
        return r;
    }

    /// `acquireReader`, or null at once while all are in use.
    pub fn tryReader(s: *Store, io: std.Io) ?*Store {
        const p = &s.readers;
        if (p.all.len == 0) return null;
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        if (p.free_len == 0) return null;
        p.free_len -= 1;
        return p.free[p.free_len];
    }

    pub fn releaseReader(s: *Store, io: std.Io, r: *Store) void {
        const p = &s.readers;
        p.mutex.lockUncancelable(io);
        defer p.mutex.unlock(io);
        p.free[p.free_len] = r;
        p.free_len += 1;
        p.freed.signal(io);
    }

    /// Whether an outside call failed with `err` because the server is stopping, and not
    /// because of the service.
    pub fn interrupted(s: *Store, err: anyerror) bool {
        if (err == error.Canceled) s.stopping.store(true, .release);
        return s.stopping.load(.acquire);
    }

    /// Leave the store as a killed process leaves its database: an open transaction is
    /// rolled back, memory tables are empty, and nothing is locked or running. For
    /// simulations (norn), where the server's tasks are dropped mid-call but the store
    /// lives on in the test, standing in for the file on disk. Call it after the server
    /// is gone and before the next one starts. It does not model a power loss, which can
    /// also undo the last commits made without `sync`.
    pub fn afterCrash(s: *Store) Error!void {
        s.db.exec("ROLLBACK") catch {}; // fails when no transaction was open
        s.db.exec("DELETE FROM mem.records") catch return error.StoreFailed;
        s.mutex = .init;
        s.running = .{};
        s.claims = .{};
        s.stopping = .init(false);
        s.memory_len = 0;
        s.mem_version = (try s.diskVersion()) + (1 << 40);
    }

    /// The database file's absolute path; "" in memory.
    pub fn filePath(s: *Store, arena: std.mem.Allocator) Error![]const u8 {
        var st = s.db.prepare("SELECT file FROM pragma_database_list WHERE name = 'main'") catch return error.StoreFailed;
        defer st.deinit();
        if (!(st.step() catch return error.StoreFailed)) return error.StoreFailed;
        return (try st.text(arena, 0)) orelse "";
    }

    /// Fails when another process migrated the database since this one opened it: this
    /// version of the app would read and write records in the old shape.
    /// Whether the next transactions reach the disk before they count as done
    /// (`synchronous = FULL`), which a power loss cannot undo, or some time later. For
    /// calls yes, unless the app chose otherwise (`durable`); no for what may be lost:
    /// traces, budgets, when a caller was last seen, feeds. Not inside a transaction.
    pub fn sync(s: *Store, on: bool) void {
        const want = on and s.durable;
        if (want == s.syncing) return;
        s.db.exec(if (want) "PRAGMA synchronous = FULL" else "PRAGMA synchronous = NORMAL") catch return;
        s.syncing = want;
    }

    pub fn begin(s: *Store) Error!void {
        s.db.run(if (s.main == null) "BEGIN IMMEDIATE" else "BEGIN", .{}) catch return error.StoreFailed;
        errdefer s.rollback();
        if (try s.migrationCount() != s.migrations) {
            std.log.scoped(.bifrost).warn("the database was migrated by a newer version of the app: stop this one", .{});
            return error.StoreFailed;
        }
    }

    pub fn commit(s: *Store) Error!void {
        s.db.run("COMMIT", .{}) catch return error.StoreFailed;
    }

    /// Let calls share disk syncs from now on (flush.zig). Does nothing for a database in
    /// memory, without `durable`, or when its log cannot be opened: then each call syncs.
    pub fn openFlusher(s: *Store, io: std.Io, gpa: std.mem.Allocator) Error!void {
        if (!s.durable or s.flusher.log != null) return;
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const path = try s.filePath(arena_state.allocator());
        if (path.len == 0) return;
        // A read makes sure that SQLite has opened the log, and so that there is one.
        _ = try s.migrationCount();
        s.flusher.open(io, arena_state.allocator(), path) catch |err|
            std.log.scoped(.bifrost).warn("each write syncs the disk by itself: cannot open the log of {s}: {s}", .{ path, @errorName(err) });
    }

    pub fn closeFlusher(s: *Store, io: std.Io) void {
        s.flusher.close(io);
    }

    /// Whether the next transaction may end with `commitUnsynced`: call it before `begin`,
    /// and `sync(true)` after its end.
    pub fn deferSync(s: *Store) bool {
        if (s.flusher.log == null or !s.durable) return false;
        s.sync(false);
        return !s.syncing;
    }

    /// `commit`, leaving the sync to `Flusher.wait` with the commit's number.
    pub fn commitUnsynced(s: *Store) Error!void {
        try s.commit();
        _ = s.flusher.committed.fetchAdd(1, .release);
    }

    pub fn rollback(s: *Store) void {
        s.db.run("ROLLBACK", .{}) catch {};
    }

    /// Number of stored records, across all tables.
    pub fn recordCount(s: *Store) Error!usize {
        var st = s.db.prepare("SELECT (SELECT count(*) FROM records) + (SELECT count(*) FROM mem.records)") catch return error.StoreFailed;
        defer st.deinit();
        _ = st.step() catch return error.StoreFailed;
        return @intCast(st.int(0));
    }

    /// Current version of a record, 0 when absent.
    pub fn version(s: *Store, table: []const u8, id: []const u8) Error!i64 {
        var st = s.db.prepare(s.sqlOf(table, "SELECT version FROM records WHERE tbl = ? AND id = ?")) catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{ table, id }) catch return error.StoreFailed;
        return if (st.step() catch return error.StoreFailed) st.int(0) else 0;
    }

    fn load(s: *Store, arena: std.mem.Allocator, table: []const u8, id: []const u8) Error!?Loaded {
        var st = s.db.prepare(s.sqlOf(table, "SELECT version, body FROM records WHERE tbl = ? AND id = ?")) catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{ table, id }) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return null;
        return .{ .version = st.int(0), .body = (try st.text(arena, 1)) orelse "" };
    }

    fn list(s: *Store, arena: std.mem.Allocator, table: []const u8, after: ?[]const u8, limit: usize) Error![]const Listed {
        var st = s.db.prepare(s.sqlOf(table, "SELECT id, version, body FROM records WHERE tbl = ? AND id > ? ORDER BY id LIMIT ?")) catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{ table, after orelse "", limit }) catch return error.StoreFailed;
        var out: std.ArrayList(Listed) = .empty;
        while (st.step() catch return error.StoreFailed) try out.append(arena, .{
            .id = (try st.text(arena, 0)) orelse "",
            .version = st.int(1),
            .record = (try st.text(arena, 2)) orelse "",
        });
        return out.items;
    }

    /// Put a record in place with a given version (trace replay only; the store-wide
    /// counter is raised past it so later writes still get fresh versions).
    /// Seeds both the disk and the memory table: a replay may mark the table memory
    /// only once its op reads it.
    pub fn seed(s: *Store, table: []const u8, id: []const u8, ver: i64, body: []const u8) Error!void {
        s.db.run("INSERT OR REPLACE INTO records (tbl, id, version, body) VALUES (?, ?, ?, ?)", .{ table, id, ver, body }) catch return error.StoreFailed;
        s.db.run("INSERT OR REPLACE INTO mem.records (tbl, id, version, body) VALUES (?, ?, ?, ?)", .{ table, id, ver, body }) catch return error.StoreFailed;
        s.mem_version = @max(s.mem_version, ver);
        s.db.run("UPDATE meta SET v = max(v, ?) WHERE k = 'version'", .{ver}) catch return error.StoreFailed;
    }

    // ---- claims of calls that are outside (claims.zig) ----

    /// Remember what the call `op` with `idem_key` claims, on disk before it goes
    /// outside. Not in a transaction.
    pub fn saveHeld(s: *Store, arena: std.mem.Allocator, op: []const u8, idem_key: []const u8, items: []const claims_mod.Item, now_ns: i64) Error!void {
        const json = try std.json.Stringify.valueAlloc(arena, items, .{});
        s.db.run("INSERT OR REPLACE INTO held (op, idem_key, items, created_ns) VALUES (?, ?, ?, ?)", .{ op, idem_key, json, now_ns }) catch return error.StoreFailed;
    }

    /// The call ended.
    pub fn dropHeld(s: *Store, op: []const u8, idem_key: []const u8) Error!void {
        s.db.run("DELETE FROM held WHERE op = ? AND idem_key = ?", .{ op, idem_key }) catch return error.StoreFailed;
    }

    /// Give the stored claims to orphans until `until_ns`. Everything lives in `arena`.
    /// Returns how many calls they are of.
    pub fn loadHeld(s: *Store, arena: std.mem.Allocator, until_ns: i64) Error!usize {
        var st = s.db.prepare("SELECT op, idem_key, items FROM held") catch return error.StoreFailed;
        defer st.deinit();
        var n: usize = 0;
        while (st.step() catch return error.StoreFailed) : (n += 1) {
            const h = try arena.create(claims_mod.Holder);
            h.* = .{ .until_ns = until_ns };
            const items = std.json.parseFromSliceLeaky([]const claims_mod.Item, arena, (try st.text(arena, 2)).?, .{ .allocate = .alloc_always }) catch return error.StoreFailed;
            try s.claims.add(arena, h, try claims_mod.keyItem(arena, (try st.text(arena, 0)).?, (try st.text(arena, 1)).?));
            for (items) |i| try s.claims.add(arena, h, i);
        }
        return n;
    }

    /// Forget the orphans of `loadHeld`; the stored claims stay.
    pub fn dropOrphans(s: *Store, io: std.Io) void {
        while (true) {
            var at = s.claims.first;
            while (at) |h| : (at = h.next) if (h.until_ns != null) break;
            s.claims.release(io, at orelse return);
        }
    }

    // ---- traces ----

    /// How many traces are kept; older ones are dropped as new ones arrive.
    pub const trace_retention = 10_000;

    /// Which document of a trace: the contract's (`GET /_agent/trace/{id}`) or the
    /// replay record (`GET /_agent/trace/{id}/replay`).
    pub const TraceDoc = enum { contract, replay };

    pub fn saveTrace(s: *Store, id: []const u8, owner: []const u8, body: []const u8, replay: []const u8) Error!void {
        s.sync(false);
        defer s.sync(true);
        s.db.run("BEGIN IMMEDIATE", .{}) catch return error.StoreFailed;
        errdefer s.rollback();
        s.db.run("INSERT OR REPLACE INTO traces (id, owner, body, replay) VALUES (?, ?, ?, ?)", .{ id, owner, body, replay }) catch return error.StoreFailed;
        s.db.run("DELETE FROM traces WHERE seq <= (SELECT max(seq) FROM traces) - ?", .{@as(i64, trace_retention)}) catch return error.StoreFailed;
        try s.commit();
    }

    /// `owner`: the subject whose call it was; "" when the op takes no credential.
    pub const OwnedDoc = struct { body: []const u8, owner: []const u8 };

    pub fn loadTrace(s: *Store, arena: std.mem.Allocator, id: []const u8, doc: TraceDoc) Error!?OwnedDoc {
        const sql = switch (doc) {
            .contract => "SELECT body, owner FROM traces WHERE id = ?",
            .replay => "SELECT replay, owner FROM traces WHERE id = ? AND replay != ''",
        };
        var st = s.db.prepare(sql) catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{id}) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return null;
        return .{ .body = (try st.text(arena, 0)) orelse "", .owner = (try st.text(arena, 1)) orelse "" };
    }

    /// A fresh record version. Call it in a transaction, which keeps other processes from
    /// taking the same one. Two statements and no `RETURNING`: SQLite collects returned rows
    /// in a temporary table, and making one for every record written cost more than the write.
    pub fn nextVersion(s: *Store) Error!i64 {
        const v = blk: {
            var st = s.db.prepare("SELECT v FROM meta WHERE k = 'version'") catch return error.StoreFailed;
            defer st.deinit();
            if (!(st.step() catch return error.StoreFailed)) return error.StoreFailed;
            break :blk st.int(0) + 1;
        };
        s.db.run("UPDATE meta SET v = ? WHERE k = 'version'", .{v}) catch return error.StoreFailed;
        return v;
    }

    /// Apply one write. Inserting an existing id or changing a missing one is
    /// `error.StoreFailed`; `Tx` checks both first so handlers see them as reads.
    pub fn apply(s: *Store, w: Write) Error!void {
        const mem = s.isMemory(w.table);
        const v = if (mem) blk: {
            s.mem_version += 1;
            break :blk s.mem_version;
        } else try s.nextVersion();
        const sql = switch (w.kind) {
            .insert => if (mem) comptime memSql("INSERT INTO records (tbl, id, version, body) VALUES (?1, ?2, ?3, ?4)") else "INSERT INTO records (tbl, id, version, body) VALUES (?1, ?2, ?3, ?4)",
            .update => if (mem) comptime memSql("UPDATE records SET version = ?3, body = ?4 WHERE tbl = ?1 AND id = ?2") else "UPDATE records SET version = ?3, body = ?4 WHERE tbl = ?1 AND id = ?2",
            .delete => if (mem) comptime memSql("DELETE FROM records WHERE tbl = ?1 AND id = ?2 AND ?3 >= 0 AND ?4 IS NOT NULL") else "DELETE FROM records WHERE tbl = ?1 AND id = ?2 AND ?3 >= 0 AND ?4 IS NOT NULL",
        };
        s.db.run(sql, .{ w.table, w.id, v, w.body orelse "" }) catch return error.StoreFailed;
        if (s.db.changes() != 1) return error.StoreFailed;
    }

    /// Insert or replace record `id` of `table` (a feed's write: no plan, no
    /// idempotency row, no trace). Call between `begin` and `commit`.
    pub fn put(s: *Store, table: []const u8, id: []const u8, body: []const u8) Error!void {
        const kind: WriteKind = if (try s.version(table, id) == 0) .insert else .update;
        return s.apply(.{ .kind = kind, .table = table, .id = id, .body = body });
    }

    /// Delete record `id` of `table` if it exists (a feed's write). Returns whether it did.
    pub fn remove(s: *Store, table: []const u8, id: []const u8) Error!bool {
        if (try s.version(table, id) == 0) return false;
        try s.apply(.{ .kind = .delete, .table = table, .id = id });
        return true;
    }

    /// `query` (which names the table `records`) against the memory table when
    /// `table` is kept in memory.
    fn sqlOf(s: *const Store, table: []const u8, comptime query: []const u8) []const u8 {
        return if (s.isMemory(table)) comptime memSql(query) else query;
    }

    // ---- plans ----

    pub const Plan = struct {
        op: []const u8,
        idem_key: []const u8,
        input_hash: []const u8,
        reads: []const Read,
        writes: []const Write,
        data: []const u8,
        expires_ns: i64,
        used: bool,
        /// The planned request body, for the commit's trace.
        input: []const u8 = "",
        /// Outside calls the plan would make (with their `planned` responses). A plan
        /// that has any is committed by running the call live again.
        externals: []const ExternalCall = &.{},
    };

    pub fn savePlan(s: *Store, arena: std.mem.Allocator, token: []const u8, p: Plan) Error!void {
        const reads = try std.json.Stringify.valueAlloc(arena, p.reads, .{});
        const writes = try std.json.Stringify.valueAlloc(arena, p.writes, .{});
        const externals = try std.json.Stringify.valueAlloc(arena, p.externals, .{});
        s.db.run("INSERT INTO plans (token, op, idem_key, input_hash, reads, writes, data, expires_ns, input, externals) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", .{
            token, p.op, p.idem_key, p.input_hash, reads, writes, p.data, p.expires_ns, p.input, externals,
        }) catch return error.StoreFailed;
    }

    pub fn loadPlan(s: *Store, arena: std.mem.Allocator, token: []const u8) Error!?Plan {
        var st = s.db.prepare("SELECT op, idem_key, input_hash, reads, writes, data, expires_ns, used, input, externals FROM plans WHERE token = ?") catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{token}) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return null;
        const opts: std.json.ParseOptions = .{ .allocate = .alloc_always };
        return .{
            .op = (try st.text(arena, 0)).?,
            .idem_key = (try st.text(arena, 1)).?,
            .input_hash = (try st.text(arena, 2)).?,
            .reads = std.json.parseFromSliceLeaky([]const Read, arena, (try st.text(arena, 3)).?, opts) catch return error.StoreFailed,
            .writes = std.json.parseFromSliceLeaky([]const Write, arena, (try st.text(arena, 4)).?, opts) catch return error.StoreFailed,
            .data = (try st.text(arena, 5)).?,
            .expires_ns = st.int(6),
            .used = st.int(7) != 0,
            .input = (try st.text(arena, 8)) orelse "",
            .externals = std.json.parseFromSliceLeaky([]const ExternalCall, arena, (try st.text(arena, 9)) orelse "[]", opts) catch return error.StoreFailed,
        };
    }

    pub fn markPlanUsed(s: *Store, token: []const u8) Error!void {
        s.db.run("UPDATE plans SET used = 1 WHERE token = ?", .{token}) catch return error.StoreFailed;
    }

    // ---- idempotency ----

    pub const Remembered = struct { input_hash: []const u8, status: u16, response: []const u8 };

    pub fn recall(s: *Store, arena: std.mem.Allocator, op: []const u8, key: []const u8) Error!?Remembered {
        var st = s.db.prepare("SELECT input_hash, status, response FROM idempotency WHERE op = ? AND idem_key = ?") catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{ op, key }) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return null;
        return .{
            .input_hash = (try st.text(arena, 0)).?,
            .status = @intCast(st.int(1)),
            .response = (try st.text(arena, 2)).?,
        };
    }

    pub fn remember(s: *Store, op: []const u8, key: []const u8, now_ns: i64, r: Remembered) Error!void {
        s.db.run("INSERT OR REPLACE INTO idempotency (op, idem_key, input_hash, status, response, created_ns) VALUES (?, ?, ?, ?, ?, ?)", .{
            op, key, r.input_hash, r.status, r.response, now_ns,
        }) catch return error.StoreFailed;
    }

    /// How many rows of one table a `prune` deletes at most: it holds the store lock.
    pub const prune_batch = 500;

    /// Forget calls that ended before `now_ns - window_ns`: idempotency rows, finished
    /// jobs and decided or expired approvals. Plans go a day after they expired (or
    /// `window_ns`, when shorter), unless a job still has to apply them, and budget
    /// windows once they started before `budget_before_ns`. Queued and running jobs and
    /// pending approvals stay. Returns whether a batch was full, so there may be more.
    pub fn prune(s: *Store, now_ns: i64, window_ns: i64, budget_before_ns: i64) Error!bool {
        const n: i64 = prune_batch;
        const before = now_ns - window_ns;
        const plans_before = now_ns - @min(window_ns, std.time.ns_per_day);
        var full = false;
        // Rows written before they had a time count from now on.
        full = try s.pruneOne("UPDATE idempotency SET created_ns = max(?1, 1) WHERE (op, idem_key) IN (SELECT op, idem_key FROM idempotency WHERE created_ns = 0 LIMIT ?2)", now_ns, n) or full;
        full = try s.pruneOne("DELETE FROM idempotency WHERE (op, idem_key) IN (SELECT op, idem_key FROM idempotency WHERE created_ns < ?1 AND created_ns > 0 LIMIT ?2)", before, n) or full;
        full = try s.pruneOne("DELETE FROM jobs WHERE id IN (SELECT id FROM jobs WHERE updated_ns < ?1 AND status NOT IN ('queued', 'running') LIMIT ?2)", before, n) or full;
        full = try s.pruneOne("DELETE FROM approvals WHERE id IN (SELECT id FROM approvals WHERE max(expires_ns, decided_ns) < ?1 LIMIT ?2)", before, n) or full;
        full = try s.pruneOne("DELETE FROM plans WHERE token IN (SELECT token FROM plans WHERE expires_ns < ?1 AND NOT EXISTS (SELECT 1 FROM jobs WHERE commit_token = token AND status IN ('queued', 'running')) LIMIT ?2)", plans_before, n) or full;
        full = try s.pruneOne("DELETE FROM held WHERE (op, idem_key) IN (SELECT op, idem_key FROM held WHERE created_ns < ?1 LIMIT ?2)", plans_before, n) or full;
        full = try s.pruneOne("DELETE FROM budgets WHERE caller IN (SELECT caller FROM budgets WHERE window_start_ns < ?1 LIMIT ?2)", budget_before_ns, n) or full;
        return full;
    }

    fn pruneOne(s: *Store, comptime sql: []const u8, before_ns: i64, limit: i64) Error!bool {
        s.db.run(sql, .{ before_ns, limit }) catch return error.StoreFailed;
        return s.db.changes() == limit;
    }

    /// Cost units a caller spent in its current budget window.
    pub const Usage = struct { window_start_ns: i64, used: i64 };

    pub fn usage(s: *Store, caller: []const u8) Error!?Usage {
        var st = s.db.prepare("SELECT window_start_ns, used FROM budgets WHERE caller = ?") catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{caller}) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return null;
        return .{ .window_start_ns = st.int(0), .used = st.int(1) };
    }

    // ---- credentials (bearer tokens; only their SHA-256 is kept) ----

    pub const Credential = struct { hash: []const u8, subject: []const u8, seen_ns: i64 };

    /// Whose bearer token this is, or null when it is unknown or revoked. Works on a
    /// reader too.
    pub fn credential(s: *Store, arena: std.mem.Allocator, token: []const u8) Error!?Credential {
        const hash = try hashHex(arena, token);
        var st = s.db.prepare("SELECT subject, seen_ns FROM credentials WHERE hash = ?") catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{hash}) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return null;
        return .{ .hash = hash, .subject = (try st.text(arena, 0)) orelse return null, .seen_ns = st.int(1) };
    }

    /// How exactly the time a credential was last used is kept. Writing it down for every
    /// request would make every read of a signed-in caller a write.
    pub const seen_every_ns = std.time.ns_per_s;

    /// Whether `c`'s use at `now_ns` is worth `sawCredential`.
    pub fn seenIsOld(c: Credential, now_ns: i64) bool {
        return now_ns - c.seen_ns >= seen_every_ns or now_ns < c.seen_ns;
    }

    /// Note that `c` was used at `now_ns`. Not in a transaction, and not with a read open:
    /// SQLite would then not wait for the write lock (`busy_timeout`) but fail at once, and a
    /// reader connection holds that lock for a moment when it catches a commit half way.
    pub fn sawCredential(s: *Store, c: Credential, now_ns: i64) Error!void {
        s.sync(false);
        defer s.sync(true);
        s.db.run("BEGIN IMMEDIATE", .{}) catch return error.StoreFailed;
        errdefer s.rollback();
        s.db.run("UPDATE credentials SET seen_ns = ? WHERE hash = ?", .{ now_ns, c.hash }) catch return error.StoreFailed;
        // Nothing to note when it was revoked since it was looked up.
        if (s.db.changes() == 1) try s.markSeen(c.subject, now_ns);
        try s.commit();
    }

    /// The record table where the host keeps when each subject was last seen (a
    /// request with its credential, or the credential's issue): `{"seen_ns": N}` under
    /// the subject's id. Ops read it like any record (recorded, replayed); a plan that
    /// read it goes stale when its subject is seen again.
    pub const seen_table = "_seen";

    fn markSeen(s: *Store, subject: []const u8, now_ns: i64) Error!void {
        const v = try s.nextVersion();
        var buf: [48]u8 = undefined;
        const body = std.fmt.bufPrint(&buf, "{{\"seen_ns\":{d}}}", .{now_ns}) catch return error.StoreFailed;
        s.db.run("INSERT OR REPLACE INTO records (tbl, id, version, body) VALUES (?, ?, ?, ?)", .{ seen_table, subject, v, body }) catch return error.StoreFailed;
    }

    /// Keep a newly issued token (its hash) for `subject`.
    pub fn saveCredential(s: *Store, arena: std.mem.Allocator, token: []const u8, subject: []const u8, now_ns: i64) Error!void {
        s.db.run("INSERT INTO credentials (hash, subject, created_ns, seen_ns) VALUES (?, ?, ?, ?)", .{ try hashHex(arena, token), subject, now_ns, now_ns }) catch return error.StoreFailed;
        try s.markSeen(subject, now_ns);
    }

    /// Forget every token of `subject`.
    pub fn hasCredentials(s: *Store, subject: []const u8) Error!bool {
        var st = s.db.prepare("SELECT 1 FROM credentials WHERE subject = ? LIMIT 1") catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{subject}) catch return error.StoreFailed;
        return st.step() catch return error.StoreFailed;
    }

    /// The subject of `token`, like `authenticate`, without counting it as use.
    pub fn subjectOf(s: *Store, arena: std.mem.Allocator, token: []const u8) Error!?[]const u8 {
        var st = s.db.prepare("SELECT subject FROM credentials WHERE hash = ?") catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{try hashHex(arena, token)}) catch return error.StoreFailed;
        if (!(st.step() catch return error.StoreFailed)) return null;
        return st.text(arena, 0);
    }

    pub fn revokeCredentials(s: *Store, subject: []const u8) Error!void {
        s.db.run("DELETE FROM credentials WHERE subject = ?", .{subject}) catch return error.StoreFailed;
    }

    /// How many subjects used a credential at or after `since_ns`.
    pub fn activeSince(s: *Store, since_ns: i64) Error!usize {
        var st = s.db.prepare("SELECT count(DISTINCT subject) FROM credentials WHERE seen_ns >= ?") catch return error.StoreFailed;
        defer st.deinit();
        st.bindAll(.{since_ns}) catch return error.StoreFailed;
        _ = st.step() catch return error.StoreFailed;
        return @intCast(st.int(0));
    }

    pub fn saveUsage(s: *Store, caller: []const u8, u: Usage) Error!void {
        s.sync(false);
        defer s.sync(true);
        s.db.run("INSERT OR REPLACE INTO budgets (caller, window_start_ns, used) VALUES (?, ?, ?)", .{
            caller, u.window_start_ns, u.used,
        }) catch return error.StoreFailed;
    }
};

pub const Approval = struct {
    id: []const u8,
    op: []const u8,
    idem_key: []const u8,
    /// The request body awaiting approval.
    input: []const u8,
    /// JSON array of effects.
    effects: []const u8,
    /// `pending`, `approved` or `rejected` as stored; `expired` is derived on read. Between
    /// a human's yes and the end of the call also `approving` (for the server to run) and
    /// `running`, both shown as `pending`.
    status: []const u8,
    requested_ns: i64,
    expires_ns: i64,
    /// 0 while pending.
    decided_ns: i64 = 0,
    reason: ?[]const u8 = null,
    trace: []const u8,
    /// The envelope of the call once it ran after approval. While `pending`: how the last
    /// run failed (never shown to callers).
    response: ?[]const u8 = null,
    /// The subject who asked, for an op with `Route.auth`; "" otherwise.
    owner: []const u8 = "",
};

const approval_columns = "id, op, idem_key, input, effects, status, requested_ns, expires_ns, decided_ns, reason, trace, response, owner";

fn approvalRow(st: sqlite.Stmt, arena: std.mem.Allocator) Error!Approval {
    return .{
        .id = (try st.text(arena, 0)).?,
        .op = (try st.text(arena, 1)).?,
        .idem_key = (try st.text(arena, 2)).?,
        .input = (try st.text(arena, 3)).?,
        .effects = (try st.text(arena, 4)).?,
        .status = (try st.text(arena, 5)).?,
        .requested_ns = st.int(6),
        .expires_ns = st.int(7),
        .decided_ns = st.int(8),
        .reason = try st.text(arena, 9),
        .trace = (try st.text(arena, 10)).?,
        .response = try st.text(arena, 11),
        .owner = (try st.text(arena, 12)) orelse "",
    };
}

pub fn saveApproval(s: *Store, a: Approval) Error!void {
    s.db.run("INSERT OR REPLACE INTO approvals (" ++ approval_columns ++ ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", .{
        a.id, a.op, a.idem_key, a.input, a.effects, a.status, a.requested_ns, a.expires_ns, a.decided_ns, a.reason, a.trace, a.response, a.owner,
    }) catch return error.StoreFailed;
}

pub fn loadApproval(s: *Store, arena: std.mem.Allocator, id: []const u8) Error!?Approval {
    var st = s.db.prepare("SELECT " ++ approval_columns ++ " FROM approvals WHERE id = ?") catch return error.StoreFailed;
    defer st.deinit();
    st.bindAll(.{id}) catch return error.StoreFailed;
    if (!(st.step() catch return error.StoreFailed)) return null;
    return try approvalRow(st, arena);
}

/// The newest approval requested for `op` with Idempotency-Key `key`.
pub fn approvalFor(s: *Store, arena: std.mem.Allocator, op: []const u8, key: []const u8) Error!?Approval {
    var st = s.db.prepare("SELECT " ++ approval_columns ++ " FROM approvals WHERE op = ? AND idem_key = ? ORDER BY requested_ns DESC LIMIT 1") catch return error.StoreFailed;
    defer st.deinit();
    st.bindAll(.{ op, key }) catch return error.StoreFailed;
    if (!(st.step() catch return error.StoreFailed)) return null;
    return try approvalRow(st, arena);
}

/// Approvals, newest first; only those without an outcome when `pending_only`.
pub fn listApprovals(s: *Store, arena: std.mem.Allocator, pending_only: bool, limit: usize) Error![]const Approval {
    var st = s.db.prepare("SELECT " ++ approval_columns ++ " FROM approvals WHERE (? = 0 OR status IN ('pending', 'approving', 'running')) ORDER BY requested_ns DESC LIMIT ?") catch return error.StoreFailed;
    defer st.deinit();
    st.bindAll(.{ pending_only, limit }) catch return error.StoreFailed;
    var out: std.ArrayList(Approval) = .empty;
    while (st.step() catch return error.StoreFailed) try out.append(arena, try approvalRow(st, arena));
    return out.items;
}

/// One background run of an operation (contract 2.1), as stored.
/// How far a running job got (contract 2.1 `progress`): `done` of `total` units of
/// work, and a short note for the caller.
pub const Progress = struct {
    done: u64,
    total: ?u64 = null,
    message: []const u8 = "",
};

/// A running job as `Running` keeps it; slices point into the board's buffers and are
/// copied out by `Running.snapshot`.
pub const RunningJob = struct {
    id: []const u8,
    op: []const u8,
    trace: []const u8,
    created_ns: i64,
    updated_ns: i64,
    /// See `Job.owner`.
    owner: []const u8,
    progress: ?Progress = null,
};

/// The jobs being run and their progress. A run holds `Store.mutex` from start to end,
/// so a GET or an event stream that waited for it would see nothing until the job
/// ended; they read running jobs here instead, under this board's own lock. Fixed size
/// and allocation-free: a job that does not fit (too many at once, a name or message
/// too long) is simply not listed, and readers fall back to the store, waiting as
/// before. Messages longer than the buffer are cut.
pub const Running = struct {
    mutex: std.Io.Mutex = .init,
    slots: [max]Slot = @splat(.{}),

    pub const max = 16;

    const Slot = struct {
        used: bool = false,
        id: Buf(64) = .{},
        op: Buf(128) = .{},
        trace: Buf(32) = .{},
        owner: Buf(256) = .{},
        created_ns: i64 = 0,
        updated_ns: i64 = 0,
        has_progress: bool = false,
        done: u64 = 0,
        total: ?u64 = null,
        message: Buf(256) = .{},
    };

    fn Buf(comptime n: usize) type {
        return struct {
            bytes: [n]u8 = undefined,
            len: usize = 0,
            fn set(b: *@This(), v: []const u8) bool {
                if (v.len > n) return false;
                @memcpy(b.bytes[0..v.len], v);
                b.len = v.len;
                return true;
            }
            fn setCut(b: *@This(), v: []const u8) void {
                const k = @min(v.len, n);
                @memcpy(b.bytes[0..k], v[0..k]);
                b.len = k;
            }
            fn get(b: *const @This()) []const u8 {
                return b.bytes[0..b.len];
            }
        };
    }

    fn find(r: *Running, id: []const u8) ?*Slot {
        for (&r.slots) |*sl| if (sl.used and std.mem.eql(u8, sl.id.get(), id)) return sl;
        return null;
    }

    /// List job `j` as running.
    pub fn start(r: *Running, io: std.Io, j: Job) void {
        r.mutex.lockUncancelable(io);
        defer r.mutex.unlock(io);
        const sl = r.find(j.id) orelse for (&r.slots) |*free| {
            if (!free.used) break free;
        } else return;
        sl.* = .{};
        if (!sl.id.set(j.id) or !sl.op.set(j.op) or !sl.trace.set(j.trace) or !sl.owner.set(j.owner)) return;
        sl.created_ns = j.created_ns;
        sl.updated_ns = j.updated_ns;
        sl.used = true;
    }

    /// Record job `id`'s progress at `now_ns`; nothing when it is not listed.
    pub fn report(r: *Running, io: std.Io, id: []const u8, now_ns: i64, p: Progress) void {
        r.mutex.lockUncancelable(io);
        defer r.mutex.unlock(io);
        const sl = r.find(id) orelse return;
        sl.has_progress = true;
        sl.done = p.done;
        sl.total = p.total;
        sl.message.setCut(p.message);
        sl.updated_ns = now_ns;
    }

    /// Drop job `id`: it ended (call while still holding `Store.mutex`, after saving it).
    pub fn finish(r: *Running, io: std.Io, id: []const u8) void {
        r.mutex.lockUncancelable(io);
        defer r.mutex.unlock(io);
        if (r.find(id)) |sl| sl.used = false;
    }

    /// A copy of running job `id`, allocated from `arena`; null when it is not listed.
    pub fn snapshot(r: *Running, io: std.Io, arena: std.mem.Allocator, id: []const u8) Error!?RunningJob {
        r.mutex.lockUncancelable(io);
        defer r.mutex.unlock(io);
        const sl = r.find(id) orelse return null;
        return .{
            .id = try arena.dupe(u8, sl.id.get()),
            .op = try arena.dupe(u8, sl.op.get()),
            .trace = try arena.dupe(u8, sl.trace.get()),
            .owner = try arena.dupe(u8, sl.owner.get()),
            .created_ns = sl.created_ns,
            .updated_ns = sl.updated_ns,
            .progress = if (sl.has_progress) .{ .done = sl.done, .total = sl.total, .message = try arena.dupe(u8, sl.message.get()) } else null,
        };
    }
};

pub const Job = struct {
    id: []const u8,
    op: []const u8,
    /// The starting call's Idempotency-Key, or "" when it had none.
    idem_key: []const u8,
    /// The request body the job runs with (for a commit: the plan's input).
    input: []const u8,
    /// `hashHex` of `input`: a retry with the same key must send the same input.
    input_hash: []const u8,
    /// Set when the job applies a plan (`POST /op/{name}/commit`) instead of a live call.
    commit_token: ?[]const u8 = null,
    /// `queued`, `running`, `succeeded`, `failed` or `cancelled`.
    status: []const u8,
    created_ns: i64,
    updated_ns: i64,
    /// The starting request's trace while queued, then the trace of the run.
    trace: []const u8,
    /// The run's envelope, once `succeeded` or `failed`.
    response: ?[]const u8 = null,
    /// The HTTP status of `response`.
    response_status: u16 = 0,
    /// The subject who started it, for an op with `Route.auth`; "" otherwise.
    owner: []const u8 = "",
    /// Runs begun and not ended by an orderly shutdown (`App.max_job_starts`).
    starts: u32 = 0,
};

const job_columns = "id, op, idem_key, input, input_hash, commit_token, status, created_ns, updated_ns, trace, response, response_status, owner, starts";

fn jobRow(st: sqlite.Stmt, arena: std.mem.Allocator) Error!Job {
    return .{
        .id = (try st.text(arena, 0)).?,
        .op = (try st.text(arena, 1)).?,
        .idem_key = (try st.text(arena, 2)).?,
        .input = (try st.text(arena, 3)).?,
        .input_hash = (try st.text(arena, 4)).?,
        .commit_token = try st.text(arena, 5),
        .status = (try st.text(arena, 6)).?,
        .created_ns = st.int(7),
        .updated_ns = st.int(8),
        .trace = (try st.text(arena, 9)).?,
        .response = try st.text(arena, 10),
        .response_status = @intCast(st.int(11)),
        .owner = (try st.text(arena, 12)) orelse "",
        .starts = @intCast(st.int(13)),
    };
}

pub fn saveJob(s: *Store, j: Job) Error!void {
    s.db.run("INSERT OR REPLACE INTO jobs (" ++ job_columns ++ ") VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", .{
        j.id, j.op, j.idem_key, j.input, j.input_hash, j.commit_token, j.status, j.created_ns, j.updated_ns, j.trace, j.response, @as(i64, j.response_status), j.owner, @as(i64, j.starts),
    }) catch return error.StoreFailed;
}

fn oneJob(s: *Store, arena: std.mem.Allocator, comptime where: []const u8, args: anytype) Error!?Job {
    var st = s.db.prepare("SELECT " ++ job_columns ++ " FROM jobs WHERE " ++ where ++ " LIMIT 1") catch return error.StoreFailed;
    defer st.deinit();
    st.bindAll(args) catch return error.StoreFailed;
    if (!(st.step() catch return error.StoreFailed)) return null;
    return try jobRow(st, arena);
}

pub fn loadJob(s: *Store, arena: std.mem.Allocator, id: []const u8) Error!?Job {
    return oneJob(s, arena, "id = ?", .{id});
}

/// The approval that waits longest for the server to run its call.
pub fn nextApproving(s: *Store, arena: std.mem.Allocator) Error!?Approval {
    var st = s.db.prepare("SELECT " ++ approval_columns ++ " FROM approvals WHERE status = 'approving' ORDER BY decided_ns LIMIT 1") catch return error.StoreFailed;
    defer st.deinit();
    if (!(st.step() catch return error.StoreFailed)) return null;
    return try approvalRow(st, arena);
}

/// The next approval whose run was cut off by the end of the process, or null.
pub fn nextCutApproval(s: *Store, arena: std.mem.Allocator) Error!?Approval {
    var st = s.db.prepare("SELECT " ++ approval_columns ++ " FROM approvals WHERE status = 'running' LIMIT 1") catch return error.StoreFailed;
    defer st.deinit();
    if (!(st.step() catch return error.StoreFailed)) return null;
    return try approvalRow(st, arena);
}

/// The newest job started for `op` with Idempotency-Key `key`.
pub fn jobFor(s: *Store, arena: std.mem.Allocator, op: []const u8, key: []const u8) Error!?Job {
    return oneJob(s, arena, "op = ? AND idem_key = ? ORDER BY created_ns DESC", .{ op, key });
}

/// The job started by committing plan `token`.
pub fn jobForToken(s: *Store, arena: std.mem.Allocator, token: []const u8) Error!?Job {
    return oneJob(s, arena, "commit_token = ?", .{token});
}

/// The next job to run: one left `running` by a stopped process, else the `queued` one that
/// waits longest (`updated_ns`: one put back waits behind the others).
pub fn nextJob(s: *Store, arena: std.mem.Allocator) Error!?Job {
    return oneJob(s, arena, "status IN ('queued', 'running') ORDER BY status = 'running' DESC, updated_ns, id", .{});
}

/// Jobs, newest first; only queued and running ones when `active_only`.
pub fn listJobs(s: *Store, arena: std.mem.Allocator, active_only: bool, limit: usize) Error![]const Job {
    var st = s.db.prepare("SELECT " ++ job_columns ++ " FROM jobs WHERE (? = 0 OR status IN ('queued', 'running')) ORDER BY created_ns DESC LIMIT ?") catch return error.StoreFailed;
    defer st.deinit();
    st.bindAll(.{ active_only, limit }) catch return error.StoreFailed;
    var out: std.ArrayList(Job) = .empty;
    while (st.step() catch return error.StoreFailed) try out.append(arena, try jobRow(st, arena));
    return out.items;
}

const Loaded = struct { version: i64, body: []const u8 };

/// One record returned by a list read.
pub const Listed = struct {
    id: []const u8,
    version: i64,
    record: []const u8,

    /// `record` is embedded as JSON, not as a string.
    pub fn jsonStringify(l: Listed, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("id");
        try jw.write(l.id);
        try jw.objectField("version");
        try jw.write(l.version);
        try jw.objectField("record");
        try writeRaw(jw, l.record);
        try jw.endObject();
    }
};

fn writeRaw(jw: anytype, json: []const u8) !void {
    try jw.beginWriteRaw();
    try jw.writer.writeAll(json);
    jw.endWriteRaw();
}

/// What one read saw, kept for the call's trace so it can be replayed: a `get` of one
/// record (`record` null when absent) or a `list` of a table (`records`).
pub const Observed = struct {
    kind: enum { get, list },
    table: []const u8,
    id: ?[]const u8 = null,
    version: ?i64 = null,
    /// The record's JSON text, for `get`.
    record: ?[]const u8 = null,
    limit: ?usize = null,
    /// For `list`: only ids after this one (a page cursor).
    after: ?[]const u8 = null,
    /// For `list` by `Tx.find`: the member and its value (JSON) the records matched.
    where: ?struct { field: []const u8, value: []const u8 } = null,
    /// For `list` by `Tx.select`: what was asked.
    select: ?queries.Select = null,
    records: ?[]const Listed = null,

    /// Absent members are omitted; `record` is embedded as JSON (null when the record
    /// did not exist).
    pub fn jsonStringify(o: Observed, jw: anytype) !void {
        try jw.beginObject();
        try jw.objectField("kind");
        try jw.write(@tagName(o.kind));
        try jw.objectField("table");
        try jw.write(o.table);
        switch (o.kind) {
            .get => {
                try jw.objectField("id");
                try jw.write(o.id);
                try jw.objectField("version");
                try jw.write(o.version);
                try jw.objectField("record");
                if (o.record) |r| try writeRaw(jw, r) else try jw.write(null);
            },
            .list => {
                try jw.objectField("limit");
                try jw.write(o.limit);
                if (o.after) |a| {
                    try jw.objectField("after");
                    try jw.write(a);
                }
                if (o.where) |w| {
                    try jw.objectField("where");
                    try jw.beginObject();
                    try jw.objectField("field");
                    try jw.write(w.field);
                    try jw.objectField("value");
                    try writeRaw(jw, w.value);
                    try jw.endObject();
                }
                if (o.select) |sel| {
                    try jw.objectField("select");
                    try jw.beginObject();
                    try jw.objectField("where");
                    try jw.beginArray();
                    for (sel.where) |c| {
                        try jw.beginObject();
                        try jw.objectField("field");
                        try jw.write(c.field);
                        try jw.objectField("compare");
                        try jw.write(@tagName(c.compare));
                        try jw.objectField("value");
                        try writeRaw(jw, c.value);
                        try jw.endObject();
                    }
                    try jw.endArray();
                    try jw.objectField("order_by");
                    try jw.write(sel.order_by orelse "id");
                    try jw.objectField("desc");
                    try jw.write(sel.desc);
                    if (sel.after) |a| {
                        try jw.objectField("after");
                        try jw.write(a);
                    }
                    try jw.endObject();
                }
                try jw.objectField("records");
                try jw.write(o.records);
            },
        }
        try jw.endObject();
    }
};

/// A record version observed by a call; commit re-checks it.
pub const Read = struct { table: []const u8, id: []const u8, version: i64 };

pub const WriteKind = enum { insert, update, delete };

/// One record change, as planned and as applied. `body` is the record's JSON (null for
/// deletes).
pub const Write = struct {
    kind: WriteKind,
    table: []const u8,
    id: []const u8,
    body: ?[]const u8 = null,
};

/// The store as one operation call sees it. In `.live` mode writes are applied at once
/// (inside the request's SQLite transaction); in `.plan` mode they are only recorded.
/// Either way reads see the call's own earlier writes.
/// One call to an outside service through `Tx.external`: request and response JSON.
pub const ExternalCall = struct {
    service: []const u8,
    request: []const u8,
    response: []const u8,
    /// True for a call that moves money (`Tx.money`), shown as a `money` effect; null
    /// for an ordinary outside call, so older records read the same.
    money: ?bool = null,
};

/// The outside-call name under which `Tx.issueCredential` is recorded.
pub const credential_service = "credential.issue";
const zeros = "00000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000000";

/// The call `Tx.randomBytes` records.
pub const random_service = "random.bytes";

/// A message for the live channel: to a subject's connections (`Tx.notify`), or by
/// topic (`Tx.publish`, `by_topic`).
pub const Notice = struct {
    to: ?[]const u8 = null,
    message: []const u8,
    by_topic: bool = false,
    topic: ?[]const u8 = null,
    key: ?[]const u8 = null,
    /// No message: `to`'s credentials were revoked, so its connections close.
    revoked: bool = false,
};

pub const Tx = struct {
    store: *Store,
    arena: std.mem.Allocator,
    mode: root.Mode,
    op: []const u8,
    /// Seed for ids created by this call; the Idempotency-Key when there is one.
    id_seed: []const u8,
    reads: std.ArrayList(Read) = .empty,
    writes: std.ArrayList(Write) = .empty,
    /// Every read as seen, in order, for the trace.
    observed: std.ArrayList(Observed) = .empty,
    seq: u32 = 0,
    /// Reaches outside services in `.live` mode; null: none are configured.
    externals: ?root.Externals = null,
    io: ?std.Io = null,
    /// Responses to hand back instead of calling out (trace replay), in call order.
    recorded_externals: ?[]const ExternalCall = null,
    /// Set by `App.execute` for a live call that may leave the store lock while an
    /// outside service answers: the handler is stopped (`halted`) before the call and
    /// runs again with the answer in `known`.
    leaves: bool = false,
    /// The claims of this call, which its own writes do not wait for.
    holder: ?*const claims_mod.Holder = null,
    /// Answers from earlier runs of the handler, by attempt.
    known: []const Attempt = &.{},
    /// What this run tried, in order.
    attempts: std.ArrayList(Attempt) = .empty,
    /// Why the handler's result does not count: it was stopped and must run again.
    /// An outside call was cut short because the server is stopping.
    interrupted: bool = false,
    halted: ?Halt = null,
    /// Outside calls made (or, in `.plan` mode, planned), in order.
    calls: std.ArrayList(ExternalCall) = .empty,
    /// The job this call runs as, if any: `progress` reports go to it.
    job_id: ?[]const u8 = null,
    /// The call's clock reading (Unix ns), for credentials issued.
    now_ns: i64 = 0,
    /// Tokens issued by this call (live mode): kept out of its trace.
    issued: std.ArrayList([]const u8) = .empty,
    /// Messages for the live channel, sent once the call commits (live mode).
    notices: std.ArrayList(Notice) = .empty,
    /// The live channel, and the connection a live-channel command runs for
    /// (`subscribe`, `reply`); null outside a command.
    hub: ?*live_mod.Hub = null,
    live_conn: ?*live_mod.Hub.Conn = null,

    /// Report how far the running job got (contract 2.1 `progress`), visible at once to
    /// GETs and event streams of the job. Does nothing outside a job run (live calls,
    /// plans, replays).
    pub fn progress(tx: *Tx, p: Progress) void {
        const id = tx.job_id orelse return;
        const io = tx.io orelse return;
        (tx.store.main orelse tx.store).running.report(io, id, @intCast(std.Io.Clock.real.now(io).nanoseconds), p);
    }

    /// The JSON body of record `id` in `table`, or null when absent.
    pub fn get(tx: *Tx, table: []const u8, id: []const u8) Error!?[]const u8 {
        if (tx.pending(table, id)) |w| return if (w.kind == .delete) null else w.body;
        try tx.readable(table);
        const found = try tx.store.load(tx.arena, table, id);
        try tx.noteRead(table, id, if (found) |f| f.version else 0);
        try tx.observed.append(tx.arena, .{
            .kind = .get,
            .table = table,
            .id = id,
            .version = if (found) |f| f.version else 0,
            .record = if (found) |f| f.body else null,
        });
        return if (found) |f| f.body else null;
    }

    /// Up to `limit` record bodies of `table`, ordered by id. Committed records only;
    /// list reads are not re-checked at commit (no phantom detection).
    pub fn list(tx: *Tx, table: []const u8, limit: usize) Error![]const []const u8 {
        return tx.listAfter(table, null, limit);
    }

    /// `list` starting after id `after` (exclusive): the next page of a cursor walk.
    pub fn listAfter(tx: *Tx, table: []const u8, after: ?[]const u8, limit: usize) Error![]const []const u8 {
        try tx.readable(table);
        const rows = try tx.store.list(tx.arena, table, after, limit);
        try tx.observed.append(tx.arena, .{ .kind = .list, .table = table, .limit = limit, .after = after, .records = try tx.notOwn(table, rows) });
        return bodiesOf(tx.arena, rows);
    }

    /// Up to `limit` record bodies of `table` whose top-level member `field` equals
    /// `value_json` (a JSON value: `"\"RO\""`, `3`, `true`), ordered by id. Read like
    /// `list` (committed records, recorded for the trace).
    pub fn find(tx: *Tx, table: []const u8, field: []const u8, value_json: []const u8, limit: usize) Error![]const []const u8 {
        try tx.readable(table);
        const rows = tx.store.select(tx.arena, table, .{ .where = &.{.{ .field = field, .value = value_json }}, .limit = limit }) catch |err| switch (err) {
            error.InvalidCursor => unreachable, // no cursor
            else => |e| return e,
        };
        try tx.observed.append(tx.arena, .{ .kind = .list, .table = table, .limit = limit, .where = .{ .field = field, .value = value_json }, .records = try tx.notOwn(table, rows) });
        return bodiesOf(tx.arena, rows);
    }

    /// One page of `select`: record bodies, and the cursor of the next page or null when
    /// this is the last.
    pub const Rows = struct { bodies: []const []const u8, next: ?[]const u8 };

    /// The records of `table` that `sel` selects, one page. Read like `list` (committed
    /// records and this call's own writes in live mode, recorded for the trace, not
    /// re-checked at commit). `error.InvalidCursor` when `sel.after` is not a cursor of
    /// this order. The text `sel` points to must live as long as `tx.arena`.
    pub fn select(tx: *Tx, table: []const u8, sel: queries.Select) queries.Error!Rows {
        // One more than asked tells whether there is a next page. It is recorded too, so
        // a replay, which has only recorded records, comes to the same answer.
        var more = sel;
        more.limit = sel.limit +| 1;
        // The trace is written after the handler returned, so it cannot point into the
        // caller's list.
        var asked = sel;
        asked.where = try tx.arena.dupe(queries.Where, sel.where);
        try tx.readable(table);
        const rows = try tx.store.select(tx.arena, table, more);
        try tx.observed.append(tx.arena, .{ .kind = .list, .table = table, .limit = more.limit, .select = asked, .records = try tx.notOwn(table, rows) });
        const page = rows[0..@min(rows.len, sel.limit)];
        const next = if (rows.len > sel.limit and page.len > 0) try queries.Cursor.encode(tx.arena, sel, page[page.len - 1].record, page[page.len - 1].id) else null;
        return .{ .bodies = try bodiesOf(tx.arena, page), .next = next };
    }

    /// `rows` without the records this call wrote itself (live mode): they are its own
    /// doing, not input, and replay recreates them, so the trace leaves them out.
    fn notOwn(tx: *Tx, table: []const u8, rows: []const Listed) Error![]const Listed {
        var seen: std.ArrayList(Listed) = .empty;
        for (rows) |r| if (tx.pending(table, r.id) == null) try seen.append(tx.arena, r);
        return seen.items;
    }

    fn bodiesOf(arena: std.mem.Allocator, rows: []const Listed) Error![]const []const u8 {
        const bodies = try arena.alloc([]const u8, rows.len);
        for (rows, bodies) |r, *b| b.* = r.record;
        return bodies;
    }

    /// Issue a bearer token for `subject` (an app's user id): 32 random bytes as 64
    /// hex characters, of which the store keeps only the SHA-256. Requests that send
    /// `Authorization: Bearer <token>` then run as `subject` (`Route.auth`). Shown as
    /// the effect `call credential.issue`. Plan mode issues nothing and returns
    /// "planned"; trace replay returns "<credential>", the placeholder the trace holds
    /// in place of the token.
    pub fn issueCredential(tx: *Tx, subject: []const u8) (Error || error{ExternalFailed})![]const u8 {
        const request = try std.json.Stringify.valueAlloc(tx.arena, .{ .subject = subject }, .{});
        const n = tx.calls.items.len;
        const token: []const u8 = switch (tx.mode) {
            .plan => "planned",
            .live => if (tx.recorded_externals) |recorded| blk: {
                if (n >= recorded.len or !std.mem.eql(u8, recorded[n].service, credential_service)) return error.ExternalFailed;
                break :blk std.json.parseFromSliceLeaky([]const u8, tx.arena, recorded[n].response, .{ .allocate = .alloc_always }) catch return error.ExternalFailed;
            } else blk: {
                const hex = if (try tx.again(credential_service, request, false)) |a| a.response.? else fresh: {
                    if (tx.needsMain()) return error.StoreFailed;
                    const io = tx.io orelse return error.ExternalFailed;
                    var raw: [32]u8 = undefined;
                    io.randomSecure(&raw) catch io.random(&raw);
                    break :fresh try tx.arena.dupe(u8, &std.fmt.bytesToHex(raw, .lower));
                };
                try tx.attempts.append(tx.arena, .{ .service = credential_service, .request = request, .response = hex });
                try tx.store.saveCredential(tx.arena, hex, subject, tx.now_ns);
                try tx.issued.append(tx.arena, hex);
                break :blk hex;
            },
        };
        try tx.calls.append(tx.arena, .{ .service = credential_service, .request = request, .response = try std.json.Stringify.valueAlloc(tx.arena, token, .{}) });
        return token;
    }

    /// `n` (at most 64) secure random bytes, as `2n` lowercase hex digits: for values a
    /// caller must not guess (a friend code, an invitation), where derived ids would be
    /// predictable. Recorded as the call `random.bytes`, so replay gets the same bytes;
    /// a plan gets zeros.
    pub fn randomBytes(tx: *Tx, n: usize) (Error || error{ExternalFailed})![]const u8 {
        if (n == 0 or n > 64) return error.ExternalFailed;
        const request = try std.fmt.allocPrint(tx.arena, "{{\"n\":{d}}}", .{n});
        const at = tx.calls.items.len;
        const hex: []const u8 = switch (tx.mode) {
            .plan => try tx.arena.dupe(u8, zeros[0 .. n + n]),
            .live => if (tx.recorded_externals) |recorded| blk: {
                if (at >= recorded.len or !std.mem.eql(u8, recorded[at].service, random_service)) return error.ExternalFailed;
                break :blk std.json.parseFromSliceLeaky([]const u8, tx.arena, recorded[at].response, .{ .allocate = .alloc_always }) catch return error.ExternalFailed;
            } else if (try tx.again(random_service, request, false)) |a| blk: {
                try tx.attempts.append(tx.arena, a);
                break :blk a.response.?;
            } else blk: {
                const io = tx.io orelse return error.ExternalFailed;
                var raw: [64]u8 = undefined;
                io.randomSecure(raw[0..n]) catch io.random(raw[0..n]);
                const out = try tx.arena.alloc(u8, 2 * n);
                const digits = "0123456789abcdef";
                for (raw[0..n], 0..) |b, i| {
                    out[2 * i] = digits[b >> 4];
                    out[2 * i + 1] = digits[b & 15];
                }
                try tx.attempts.append(tx.arena, .{ .service = random_service, .request = request, .response = out });
                break :blk out;
            },
        };
        try tx.calls.append(tx.arena, .{ .service = random_service, .request = request, .response = try std.json.Stringify.valueAlloc(tx.arena, hex, .{}) });
        return hex;
    }

    /// Revoke every token of `subject` (applied in live mode). Shown as the effect
    /// `call credential.revoke`.
    pub fn revokeCredentials(tx: *Tx, subject: []const u8) Error!void {
        if (tx.mode == .live and tx.recorded_externals == null) {
            if (tx.needsMain()) return error.StoreFailed;
            try tx.store.revokeCredentials(subject);
            try tx.notices.append(tx.arena, .{ .to = subject, .message = "", .revoked = true });
        }
        try tx.calls.append(tx.arena, .{ .service = "credential.revoke", .request = try std.json.Stringify.valueAlloc(tx.arena, .{ .subject = subject }, .{}), .response = "null" });
    }

    /// Send `message` (a JSON value) on the live channel (`ServeOptions.live`) to the
    /// connections of subject `to`, or to every connection when `to` is null, once the
    /// call commits. Plans and replays send nothing. Shown as the effect
    /// `call live.notify`, so a committed plan sends it too.
    pub fn notify(tx: *Tx, to: ?[]const u8, message: []const u8) Error!void {
        if (tx.mode == .live and tx.recorded_externals == null) try tx.notices.append(tx.arena, .{ .to = to, .message = message });
        const request = try std.fmt.allocPrint(tx.arena, "{{\"to\":{s},\"message\":{s}}}", .{ try std.json.Stringify.valueAlloc(tx.arena, to, .{}), message });
        try tx.calls.append(tx.arena, .{ .service = "live.notify", .request = request, .response = "null" });
    }

    /// Send `message` (a JSON value) to every live connection subscribed to `topic`, or
    /// to all when `topic` is null, once the call commits; `key` is what throttling
    /// merges on (`live.Options.throttle_ms`). Plans and replays send nothing. Shown as
    /// the effect `call live.publish`.
    pub fn publish(tx: *Tx, topic: ?[]const u8, key: ?[]const u8, message: []const u8) Error!void {
        if (tx.mode == .live and tx.recorded_externals == null) try tx.notices.append(tx.arena, .{ .message = message, .by_topic = true, .topic = topic, .key = key });
        const request = try std.fmt.allocPrint(tx.arena, "{{\"topic\":{s},\"message\":{s}}}", .{ try std.json.Stringify.valueAlloc(tx.arena, topic, .{}), message });
        try tx.calls.append(tx.arena, .{ .service = "live.publish", .request = request, .response = "null" });
    }

    /// Subscribe the connection this live-channel command runs for to `topic`. Does
    /// nothing outside a command (a replay, a test without a connection).
    pub fn subscribe(tx: *Tx, topic: []const u8) Error!void {
        const hub = tx.hub orelse return;
        const c = tx.live_conn orelse return;
        try hub.subscribe(c, topic);
    }

    /// Unsubscribe the command's connection from `topic`; whether it was subscribed.
    pub fn unsubscribe(tx: *Tx, topic: []const u8) bool {
        const hub = tx.hub orelse return false;
        const c = tx.live_conn orelse return false;
        return hub.unsubscribe(c, topic);
    }

    /// The command's connection's topics, in the order subscribed (empty outside one).
    pub fn topics(tx: *Tx) Error![]const []const u8 {
        const hub = tx.hub orelse return &.{};
        const c = tx.live_conn orelse return &.{};
        return hub.topicsOf(tx.arena, c);
    }

    /// Send `message` (JSON) to the command's connection alone, now: before anything
    /// published after it. Does nothing outside a command.
    pub fn reply(tx: *Tx, message: []const u8) void {
        const hub = tx.hub orelse return;
        const c = tx.live_conn orelse return;
        hub.reply(c, message);
    }

    /// A new id for `table`, the same on every call with the same op, idempotency key
    /// and sequence of inserts (so a plan and its commit agree): `{prefix}_{16 hex}`.
    pub fn newId(tx: *Tx, prefix: []const u8) Error![]const u8 {
        var h = std.crypto.hash.sha2.Sha256.init(.{});
        h.update(tx.op);
        h.update(&.{0});
        h.update(tx.id_seed);
        h.update(&.{0});
        h.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, tx.seq)));
        tx.seq += 1;
        const digest = h.finalResult();
        return std.fmt.allocPrint(tx.arena, "{s}_{x}", .{ prefix, digest[0..8] });
    }

    /// Insert a record. Error.Conflict when the id already exists.
    pub fn insert(tx: *Tx, table: []const u8, id: []const u8, body: []const u8) (Error || error{Conflict})!void {
        if (try tx.get(table, id) != null) return error.Conflict;
        try tx.record(.{ .kind = .insert, .table = table, .id = id, .body = body });
    }

    /// Replace a record's body. Error.NotFound when it does not exist.
    pub fn update(tx: *Tx, table: []const u8, id: []const u8, body: []const u8) (Error || error{NotFound})!void {
        if (try tx.get(table, id) == null) return error.NotFound;
        try tx.record(.{ .kind = .update, .table = table, .id = id, .body = body });
    }

    /// Delete a record. Error.NotFound when it does not exist.
    pub fn delete(tx: *Tx, table: []const u8, id: []const u8) (Error || error{NotFound})!void {
        if (try tx.get(table, id) == null) return error.NotFound;
        try tx.record(.{ .kind = .delete, .table = table, .id = id });
    }

    /// Call outside service `service` with `request` (JSON) and return its response
    /// (JSON). `.plan` mode calls nothing and returns `planned`. In `.live` mode the
    /// call goes to `externals` with a key derived from the op, the id seed (the
    /// Idempotency-Key) and the call's position, so a retried call sends the service the
    /// same key. On trace replay the recorded responses come back in order.
    pub fn external(tx: *Tx, service: []const u8, request: []const u8, planned: []const u8) (Error || error{ExternalFailed})![]const u8 {
        return tx.callOut(service, request, planned, false);
    }

    /// Move money through outside service `service`: `external`, but the call is listed
    /// as a `money` effect (`target` the service), in plans, traces and records. Plan
    /// mode moves nothing and returns `planned`; replay returns the recorded response.
    /// Routes that call it list `.money` in `gated_effects`, so a human approves first.
    pub fn money(tx: *Tx, service: []const u8, request: []const u8, planned: []const u8) (Error || error{ExternalFailed})![]const u8 {
        return tx.callOut(service, request, planned, true);
    }

    fn callOut(tx: *Tx, service: []const u8, request: []const u8, planned: []const u8, moves_money: bool) (Error || error{ExternalFailed})![]const u8 {
        const n = tx.calls.items.len;
        const response: []const u8 = if (tx.mode == .plan)
            planned
        else if (tx.recorded_externals) |recorded| blk: {
            if (n >= recorded.len or !std.mem.eql(u8, recorded[n].service, service)) return error.ExternalFailed;
            if ((recorded[n].money orelse false) != moves_money) return error.ExternalFailed;
            break :blk recorded[n].response;
        } else blk: {
            const ext = tx.externals orelse return error.ExternalFailed;
            var h = std.crypto.hash.sha2.Sha256.init(.{});
            for ([_][]const u8{ tx.op, tx.id_seed, service }) |part| {
                h.update(part);
                h.update(&.{0});
            }
            h.update(std.mem.asBytes(&std.mem.nativeToLittle(u32, @as(u32, @intCast(n)))));
            const digest = h.finalResult();
            const key = try std.fmt.allocPrint(tx.arena, "ext_{x}", .{digest[0..16]});
            if (try tx.again(service, request, moves_money)) |a| {
                try tx.attempts.append(tx.arena, a);
                break :blk a.response orelse return error.ExternalFailed;
            }
            const req: root.ExternalRequest = .{
                .io = tx.io orelse return error.ExternalFailed,
                .arena = tx.arena,
                .service = service,
                .request = request,
                .key = key,
            };
            if (tx.needsMain()) return error.ExternalFailed;
            if (tx.leaves) {
                tx.halted = .{ .outside = .{ .request = req, .money = moves_money } };
                return error.ExternalFailed;
            }
            // It keeps the store, so only claims stored by another process are left.
            for (tx.observed.items) |o| {
                const item: claims_mod.Item = .{ .table = o.table, .id = if (o.kind == .get) o.id else null };
                if (tx.store.claims.conflict(tx.holder, item) == null) continue;
                tx.halted = .{ .blocked = item };
                return error.ExternalFailed;
            }
            break :blk ext.call(ext.ctx, req) catch |err| {
                tx.interrupted = tx.store.interrupted(err);
                return error.ExternalFailed;
            };
        };
        try tx.calls.append(tx.arena, .{ .service = service, .request = request, .response = response, .money = if (moves_money) true else null });
        return response;
    }

    /// The answer an earlier run of the handler got at this point, if it asked the same.
    /// After a halt every further call fails: this run no longer counts.
    fn again(tx: *Tx, service: []const u8, request: []const u8, moves_money: bool) error{ExternalFailed}!?Attempt {
        if (tx.halted != null) return error.ExternalFailed;
        const n = tx.attempts.items.len;
        if (n >= tx.known.len) return null;
        const a = tx.known[n];
        if (a.money != moves_money or !std.mem.eql(u8, a.service, service) or !std.mem.eql(u8, a.request, request)) return null;
        return a;
    }

    /// Effects as shown to a caller: `insert invoice inv_…`, `call mail.send`,
    /// `move money via payments.refund`.
    pub fn effects(tx: *const Tx) Error![]const root.Effect {
        return effectsWith(tx.arena, tx.writes.items, tx.calls.items);
    }

    fn record(tx: *Tx, w: Write) Error!void {
        if (tx.halted != null or tx.needsMain()) return error.StoreFailed;
        if (tx.mode == .live) {
            const item: claims_mod.Item = .{ .table = w.table, .id = w.id };
            if (tx.recorded_externals == null and tx.store.claims.conflict(tx.holder, item) != null) {
                tx.halted = .{ .blocked = item };
                return error.StoreFailed;
            }
            try tx.store.apply(w);
        }
        try tx.writes.append(tx.arena, w);
    }

    /// Whether this run is on a reader (`Store.openReaders`) and so cannot do what comes
    /// next: it is stopped, and the call runs again with the store lock.
    fn needsMain(tx: *Tx) bool {
        if (tx.store.main == null) return false;
        if (tx.halted == null) tx.halted = .main;
        return true;
    }

    fn readable(tx: *Tx, table: []const u8) Error!void {
        if (tx.store.main == null) return;
        if (tx.halted != null) return error.StoreFailed;
        if ((tx.store.unfamiliar or tx.store.isMemory(table)) and tx.needsMain()) return error.StoreFailed;
    }

    fn pending(tx: *const Tx, table: []const u8, id: []const u8) ?Write {
        var i = tx.writes.items.len;
        while (i > 0) {
            i -= 1;
            const w = tx.writes.items[i];
            if (std.mem.eql(u8, w.table, table) and std.mem.eql(u8, w.id, id)) return w;
        }
        return null;
    }

    fn noteRead(tx: *Tx, table: []const u8, id: []const u8, version: i64) Error!void {
        for (tx.reads.items) |r| {
            if (std.mem.eql(u8, r.table, table) and std.mem.eql(u8, r.id, id)) return;
        }
        try tx.reads.append(tx.arena, .{ .table = table, .id = id, .version = version });
    }
};

/// One try of an outside call (or of secure random bytes) and its answer; null: it failed.
pub const Attempt = struct { service: []const u8, request: []const u8, money: bool = false, response: ?[]const u8 };

/// Why a handler was stopped before its end (`Tx.halted`).
pub const Halt = union(enum) {
    /// It needs this answer from outside.
    outside: struct { request: root.ExternalRequest, money: bool },
    /// It would write what a call that is outside has claimed.
    blocked: claims_mod.Item,
    /// It runs on a reader and needs the store itself: a write, an outside call, a table
    /// in memory, or a record type used for the first time.
    main,
};

/// The caller-visible effects of `writes`, then of the outside `calls`.
pub fn effectsWith(arena: std.mem.Allocator, writes: []const Write, calls: []const ExternalCall) Error![]const root.Effect {
    const of_writes = try effectsOf(arena, writes);
    if (calls.len == 0) return of_writes;
    const out = try arena.alloc(root.Effect, writes.len + calls.len);
    @memcpy(out[0..writes.len], of_writes);
    for (calls, out[writes.len..]) |c, *e| {
        const moves_money = c.money orelse false;
        e.* = .{
            .kind = if (moves_money) .money else .external,
            .target = c.service,
            .summary = try std.fmt.allocPrint(arena, "{s} {s}", .{ if (moves_money) "move money via" else "call", c.service }),
        };
    }
    return out;
}

/// The caller-visible effects of `writes`.
pub fn effectsOf(arena: std.mem.Allocator, writes: []const Write) Error![]const root.Effect {
    const out = try arena.alloc(root.Effect, writes.len);
    for (writes, out) |w, *e| e.* = .{
        .kind = switch (w.kind) {
            .insert => .insert,
            .update => .update,
            .delete => .delete,
        },
        .target = w.table,
        .summary = try std.fmt.allocPrint(arena, "{s} {s} {s}", .{ @tagName(w.kind), w.table, w.id }),
    };
    return out;
}

/// Lowercase hex SHA-256 of `bytes`.
pub fn hashHex(arena: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.allocPrint(arena, "{x}", .{&d});
}

const testing = std.testing;

test "Tx: live writes apply, plan writes do not, both see their own writes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();

    var plan: Tx = .{ .store = &store, .arena = arena, .mode = .plan, .op = "a.b", .id_seed = "k" };
    const id = try plan.newId("inv");
    try plan.insert("invoice", id, "{\"n\":1}");
    try testing.expectEqualStrings("{\"n\":1}", (try plan.get("invoice", id)).?);
    try testing.expectEqual(@as(i64, 0), try store.version("invoice", id));
    try testing.expectEqualStrings("insert", @tagName((try plan.effects())[0].kind));

    var live: Tx = .{ .store = &store, .arena = arena, .mode = .live, .op = "a.b", .id_seed = "k" };
    const id2 = try live.newId("inv");
    try testing.expectEqualStrings(id, id2);
    try live.insert("invoice", id2, "{\"n\":1}");
    try testing.expect(try store.version("invoice", id) > 0);
    try testing.expectError(error.Conflict, live.insert("invoice", id2, "{}"));
    try live.update("invoice", id2, "{\"n\":2}");
    try testing.expectEqualStrings("{\"n\":2}", (try live.get("invoice", id2)).?);
    try live.delete("invoice", id2);
    try testing.expectEqual(@as(?[]const u8, null), try live.get("invoice", id2));
    try testing.expectError(error.NotFound, live.update("invoice", id2, "{}"));
}

test "find matches strings, numbers, booleans and null by their JSON value" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var tx: Tx = .{ .store = &store, .arena = arena, .mode = .live, .op = "a.b", .id_seed = "k" };
    try tx.insert("g", "a", "{\"demo\":true,\"n\":1,\"c\":\"RO\",\"x\":null}");
    try tx.insert("g", "b", "{\"demo\":false,\"n\":\"1\",\"c\":\"GB\"}");
    try testing.expectEqual(@as(usize, 1), (try tx.find("g", "demo", "true", 10)).len);
    try testing.expectEqual(@as(usize, 1), (try tx.find("g", "demo", "false", 10)).len);
    try testing.expectEqual(@as(usize, 1), (try tx.find("g", "n", "1", 10)).len);
    try testing.expectEqual(@as(usize, 1), (try tx.find("g", "n", "\"1\"", 10)).len);
    try testing.expectEqual(@as(usize, 1), (try tx.find("g", "c", "\"RO\"", 10)).len);
    try testing.expectEqual(@as(usize, 2), (try tx.find("g", "x", "null", 10)).len);
}

test "versions never repeat across delete and re-create" {
    var store = try Store.open(":memory:");
    defer store.close();
    try store.apply(.{ .kind = .insert, .table = "t", .id = "x", .body = "{}" });
    const v1 = try store.version("t", "x");
    try store.apply(.{ .kind = .delete, .table = "t", .id = "x" });
    try store.apply(.{ .kind = .insert, .table = "t", .id = "x", .body = "{}" });
    try testing.expect(try store.version("t", "x") != v1);
}

test "plans and idempotency records round-trip" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();

    try store.savePlan(arena, "ct_1", .{
        .op = "a.b",
        .idem_key = "k",
        .input_hash = "h",
        .reads = &.{.{ .table = "t", .id = "x", .version = 0 }},
        .writes = &.{.{ .kind = .insert, .table = "t", .id = "x", .body = "{}" }},
        .data = "{\"ok\":1}",
        .expires_ns = 42,
        .used = false,
    });
    const p = (try store.loadPlan(arena, "ct_1")).?;
    try testing.expectEqualStrings("x", p.writes[0].id);
    try testing.expectEqual(@as(i64, 0), p.reads[0].version);
    try testing.expect(!p.used);
    try store.markPlanUsed("ct_1");
    try testing.expect((try store.loadPlan(arena, "ct_1")).?.used);

    try store.remember("a.b", "k", 1, .{ .input_hash = "h", .status = 200, .response = "{}" });
    try testing.expectEqual(@as(u16, 200), (try store.recall(arena, "a.b", "k")).?.status);
    try testing.expect(try store.recall(arena, "a.b", "other") == null);
}

test "memory tables: same reads, kept apart from disk, own versions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    store.markMemory("quote");
    try store.begin();
    try store.put("quote", "aapl", "{\"px\":1}");
    try store.put("quote", "aapl", "{\"px\":2}");
    try store.put("quote", "spy", "{\"px\":3}");
    try testing.expect(try store.remove("quote", "spy"));
    try testing.expect(!try store.remove("quote", "spy"));
    try store.commit();
    try testing.expect(try store.diskVersion() == 0);
    var st = try store.db.prepare("SELECT count(*) FROM records");
    defer st.deinit();
    _ = try st.step();
    try testing.expectEqual(@as(i64, 0), st.int(0));
    var tx: Tx = .{ .store = &store, .arena = arena, .mode = .live, .op = "q.get", .id_seed = "" };
    try testing.expectEqualStrings("{\"px\":2}", (try tx.get("quote", "aapl")).?);
    try testing.expectEqual(@as(usize, 1), (try tx.list("quote", 10)).len);
    try testing.expectEqual(@as(usize, 1), (try tx.find("quote", "px", "2", 10)).len);
    try testing.expectEqual(@as(usize, 1), try store.recordCount());
}

test "afterCrash: committed records stay; an open transaction, memory tables and locks go" {
    const io = std.testing.io;
    var s = try Store.open(":memory:");
    defer s.close();
    s.markMemory("tick");
    try s.put("order", "ord_1", "{}");
    try s.put("tick", "t_1", "{}");
    try s.mutex.lock(io);
    try s.begin();
    try s.put("order", "ord_2", "{}");
    try s.afterCrash();
    try std.testing.expect(s.mutex.tryLock());
    s.mutex.unlock(io);
    try std.testing.expect(try s.version("order", "ord_1") > 0);
    try std.testing.expectEqual(@as(i64, 0), try s.version("order", "ord_2"));
    try std.testing.expect(!s.isMemory("tick"));
    try std.testing.expectEqual(@as(usize, 1), try s.recordCount());
    try s.begin();
    try s.commit();
}

test "select: pages match a model, with and without indexes, on disk and in memory" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const Rec = struct { id: []const u8, n: ?i64, state: []const u8 };
    const n_records = 120;
    const Model = struct {
        fn less(sel: queries.Select, a: Rec, b: Rec) bool {
            if (sel.order_by != null) {
                const x = a.n orelse std.math.minInt(i64);
                const y = b.n orelse std.math.minInt(i64);
                if (x != y) return (x < y) != sel.desc;
            }
            return std.mem.lessThan(u8, a.id, b.id) != sel.desc;
        }
    };
    for ([_]bool{ false, true }) |memory| for ([_][]const queries.Index{
        &.{},
        &.{ &.{"state"}, &.{"n"} },
        &.{&.{ "state", "n" }},
    }) |indexes| {
        var prng = std.Random.DefaultPrng.init(7);
        const rnd = prng.random();
        var store = try Store.open(":memory:");
        defer store.close();
        if (memory) store.markMemory("t");
        store.declareIndexes("t", indexes);
        var tx: Tx = .{ .store = &store, .arena = arena, .mode = .live, .op = "a.b", .id_seed = "k" };
        var recs: [n_records]Rec = undefined;
        for (&recs, 0..) |*rec, i| {
            // Few distinct values, so order ties and page ends inside a tie are common.
            const n: ?i64 = if (rnd.uintLessThan(u8, 4) == 0) null else rnd.intRangeAtMost(i64, -3, 3);
            rec.* = .{ .id = try std.fmt.allocPrint(arena, "r{x:0>3}", .{(i * 37) % 4096}), .n = n, .state = if (rnd.boolean()) "open" else "it's" };
            // A null member is either written or absent.
            const body = if (n == null and rnd.boolean())
                try std.fmt.allocPrint(arena, "{{\"state\":\"{s}\"}}", .{rec.state})
            else
                try std.json.Stringify.valueAlloc(arena, .{ .n = n, .state = rec.state }, .{});
            try store.put("t", rec.id, body);
            // Another table's records never show.
            try store.put("u", rec.id, body);
            if (i == n_records / 2) while (try store.buildIndexes(arena)) {};
        }
        for (0..60) |_| {
            var where: std.ArrayList(queries.Where) = .empty;
            const state: ?[]const u8 = if (rnd.boolean()) (if (rnd.boolean()) "open" else "it's") else null;
            if (state) |v| try where.append(arena, .{ .field = "state", .value = try std.json.Stringify.valueAlloc(arena, v, .{}) });
            const min: ?i64 = if (rnd.uintLessThan(u8, 3) == 0) rnd.intRangeAtMost(i64, -3, 3) else null;
            if (min) |v| try where.append(arena, .{ .field = "n", .compare = .gte, .value = try std.fmt.allocPrint(arena, "{d}", .{v}) });
            const only_null = min == null and rnd.uintLessThan(u8, 5) == 0;
            if (only_null) try where.append(arena, .{ .field = "n", .value = "null" });
            var sel: queries.Select = .{
                .where = where.items,
                .order_by = if (rnd.uintLessThan(u8, 4) == 0) null else "n",
                .desc = rnd.boolean(),
                .limit = rnd.intRangeAtMost(usize, 1, 25),
            };
            var want: std.ArrayList(Rec) = .empty;
            for (recs) |rec| {
                if (state) |v| if (!std.mem.eql(u8, v, rec.state)) continue;
                if (min) |v| if (rec.n == null or rec.n.? < v) continue;
                if (only_null and rec.n != null) continue;
                try want.append(arena, rec);
            }
            std.mem.sort(Rec, want.items, sel, Model.less);
            var at: usize = 0;
            while (true) {
                const page = try tx.select("t", sel);
                const seen = tx.observed.items[tx.observed.items.len - 1].records.?;
                for (seen[0..page.bodies.len]) |l| {
                    try testing.expectEqualStrings(want.items[at].id, l.id);
                    at += 1;
                }
                try testing.expect(page.bodies.len <= sel.limit);
                sel.after = page.next orelse break;
            }
            try testing.expectEqual(want.items.len, at);
        }
    };
}

test "select: the recorded query does not point into the caller's list" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var store = try Store.open(":memory:");
    defer store.close();
    var tx: Tx = .{ .store = &store, .arena = arena_state.allocator(), .mode = .live, .op = "a.b", .id_seed = "k" };
    var where = [_]queries.Where{.{ .field = "n", .value = "1" }};
    _ = try tx.select("t", .{ .where = &where, .limit = 1 });
    where[0] = .{ .field = "other", .value = "2" };
    try testing.expectEqualStrings("n", tx.observed.items[0].select.?.where[0].field);
}

test "declared indexes are used, kept in the database, and dropped when no longer declared" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const plan = struct {
        fn f(s: *Store, a: std.mem.Allocator, sel: queries.Select) ![]const u8 {
            const cursor: ?queries.Cursor = if (sel.after) |t| try queries.Cursor.decode(a, sel, t) else null;
            const q = try queries.statement(a, "records", "t", try s.indexFor(a, "t", sel), sel, queries.parts(sel, cursor)[0], cursor);
            var st = try s.db.prepare(try std.mem.concat(a, u8, &.{ "EXPLAIN QUERY PLAN ", q.sql }));
            defer st.deinit();
            var out: std.ArrayList(u8) = .empty;
            while (try st.step()) try out.print(a, "{s}\n", .{(try st.text(a, 3)).?});
            return out.items;
        }
    }.f;
    const open: queries.Where = .{ .field = "state", .value = "\"open\"" };
    const newest: queries.Select = .{ .where = &.{open}, .order_by = "at", .desc = true, .limit = 5 };
    try testing.expect(std.mem.indexOf(u8, try plan(&store, arena, newest), "TEMP B-TREE") != null);

    store.declareIndexes("t", &.{ &.{ "state", "at" }, &.{"at"} });
    try testing.expect(store.index_work.load(.acquire));
    while (try store.buildIndexes(arena)) {}
    try testing.expect(!store.index_work.load(.acquire));
    var next = newest;
    next.after = try queries.Cursor.encode(arena, newest, "{\"at\":5}", "x");
    const by_at: queries.Select = .{ .order_by = "at", .limit = 5 };
    const since: queries.Select = .{ .where = &.{.{ .field = "at", .compare = .gt, .value = "3" }}, .order_by = "at", .limit = 5 };
    for ([_]struct { queries.Select, []const u8 }{
        .{ newest, "USING INDEX ix:t:state,at (<expr>=?)" },
        .{ next, "USING INDEX ix:t:state,at (<expr>=? AND <expr><?)" },
        .{ by_at, "USING INDEX ix:t:at" },
        .{ since, "USING INDEX ix:t:at (<expr>>?)" },
    }) |c| {
        const got = try plan(&store, arena, c[0]);
        if (std.mem.indexOf(u8, got, c[1]) == null) std.debug.print("want {s}, got {s}\n", .{ c[1], got });
        try testing.expect(std.mem.indexOf(u8, got, c[1]) != null);
        try testing.expect(std.mem.indexOf(u8, got, "TEMP B-TREE") == null);
    }
    try testing.expectEqual(@as(usize, 2), (try store.indexNames(arena, "main", "t")).len);

    // The next version of the app declares other indexes for the table.
    store.indexed_len = 0;
    store.declareIndexes("t", &.{&.{"at"}});
    while (try store.buildIndexes(arena)) {}
    const left = try store.indexNames(arena, "main", "t");
    try testing.expectEqual(@as(usize, 1), left.len);
    try testing.expectEqualStrings("ix:t:at", left[0]);

    // An index another process dropped: the query still answers.
    try store.db.exec("DROP INDEX \"ix:t:at\"");
    try store.put("t", "a", "{\"at\":1}");
    try testing.expectEqual(@as(usize, 1), (try store.select(arena, "t", by_at)).len);

    // Names that cannot be quoted are refused, not run.
    try testing.expectError(error.StoreFailed, store.select(arena, "t", .{ .order_by = "a\"b", .limit = 1 }));
    try testing.expectError(error.StoreFailed, store.select(arena, "t' OR 1 --", .{ .limit = 1 }));
}

test "credentials: a use is noted at most once a second, and not after a revocation" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    var s = try Store.open(":memory:");
    defer s.close();
    const second = std.time.ns_per_s;
    try s.saveCredential(a, "t0", "ana", 10 * second);
    const c = (try s.credential(a, "t0")).?;
    try std.testing.expectEqualStrings("ana", c.subject);
    try std.testing.expect(!Store.seenIsOld(c, 11 * second - 1));
    try std.testing.expect(Store.seenIsOld(c, 11 * second));
    try std.testing.expect(Store.seenIsOld(c, 9 * second)); // the clock was set back
    try s.sawCredential(c, 11 * second);
    try std.testing.expectEqual(@as(i64, 11 * second), (try s.credential(a, "t0")).?.seen_ns);
    try std.testing.expectEqual(@as(usize, 1), try s.activeSince(11 * second));

    try s.revokeCredentials("ana");
    try std.testing.expect(try s.credential(a, "t0") == null);
    const v = try s.version(Store.seen_table, "ana");
    try s.sawCredential(c, 20 * second);
    try std.testing.expectEqual(v, try s.version(Store.seen_table, "ana"));
}

test "noting a credential waits for another connection's short write lock" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var dir: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = try std.fmt.allocPrintSentinel(arena, "{s}/a.sqlite", .{dir[0..try tmp.dir.realPath(testing.io, &dir)]}, 0);
    var s = try Store.open(file);
    defer s.close();
    try s.saveCredential(arena, "tok", "ana", 1);
    var beside = try Store.open(file);
    defer beside.close();
    try beside.begin();
    const H = struct {
        fn letGo(other: *Store) void {
            testing.io.sleep(.fromMilliseconds(100), .awake) catch {};
            other.rollback();
        }
    };
    var held = try testing.io.concurrent(H.letGo, .{&beside});
    const c = (try s.credential(arena, "tok")).?;
    const noted = s.sawCredential(c, 2);
    held.await(testing.io);
    try noted;
    try testing.expectEqualStrings("ana", c.subject);
    try testing.expectEqual(@as(usize, 1), try s.activeSince(2));
    try testing.expectEqual(@as(?[]const u8, null), if (try s.credential(arena, "other")) |x| x.subject else null);
}
