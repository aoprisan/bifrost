//! Migrations: changing stored records when a record type changes in a way old records
//! do not fit (a field renamed, retyped, or added without a default).
//!
//! An app declares them in order (`ServeOptions.migrations`). At start, before anything
//! else runs, the ones this database has not had are applied in one transaction, and
//! their names are kept in it. If one fails, nothing changed and the server does not
//! start: the previous version of the app can go on with the database.

const std = @import("std");
const Store = @import("store.zig").Store;

/// One change to every record of a table. bifrost apps write `bf.migration`.
pub const Migration = struct {
    /// Unique, and never changed once a database had it: it is how the database knows.
    name: []const u8,
    table: []const u8,
    /// The table the changed records go to; null: they stay.
    to: ?[]const u8 = null,
    ctx: ?*const anyopaque = null,
    /// The new record (JSON) for an old one, or null to delete it. Must depend on
    /// nothing else. An error stops the start and undoes everything.
    change: *const fn (ctx: ?*const anyopaque, arena: std.mem.Allocator, id: []const u8, record: []const u8) anyerror!?[]const u8,
};

/// What a migration did.
pub const Applied = struct { name: []const u8, table: []const u8, read: usize = 0, changed: usize = 0, deleted: usize = 0 };

pub const Result = union(enum) {
    /// The migrations applied now, in order; none when the database was up to date.
    applied: []const Applied,
    /// Why not; the database is as before.
    refused: []const u8,
};

const page_size = 256;

/// The migrations of `all` that this database lacks, or why it does not fit them.
pub fn pending(s: *Store, arena: std.mem.Allocator, all: []const Migration) !union(enum) { todo: []const Migration, refused: []const u8 } {
    for (all, 0..) |m, i| {
        if (m.name.len == 0 or m.table.len == 0) return .{ .refused = "a migration needs a name and a table" };
        for (all[0..i]) |o| if (std.mem.eql(u8, o.name, m.name)) return .{ .refused = try std.fmt.allocPrint(arena, "two migrations are named \"{s}\"", .{m.name}) };
    }
    var st = s.db.prepare("SELECT name FROM migrations ORDER BY seq") catch return error.StoreFailed;
    defer st.deinit();
    // The app may drop its oldest migrations, so names before the first one both know
    // are fine; from there on the two lists must agree.
    var next: usize = 0;
    var unknown: ?[]const u8 = null;
    while (st.step() catch return error.StoreFailed) {
        const had = (try st.text(arena, 0)) orelse "";
        const at = for (all, 0..) |m, i| {
            if (std.mem.eql(u8, m.name, had)) break i;
        } else {
            unknown = had;
            continue;
        };
        if (at != next) return .{ .refused = try std.fmt.allocPrint(arena, "migration \"{s}\" is declared before \"{s}\", which this database already had: add new migrations at the end", .{ all[next].name, had }) };
        if (unknown) |u| if (next > 0) return .{ .refused = try newer(arena, u) };
        unknown = null;
        next += 1;
    }
    if (unknown) |u| return .{ .refused = try newer(arena, u) };
    return .{ .todo = all[next..] };
}

fn newer(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "this database had migration \"{s}\", which this version of the app does not know: run a newer version, or restore a backup from before it", .{name});
}

/// Apply what `pending` finds, all or nothing; with `dry_run`, apply and undo it. Call it
/// before the server starts. `arena` holds the result; pages of records use `gpa`.
pub fn run(s: *Store, gpa: std.mem.Allocator, arena: std.mem.Allocator, all: []const Migration, now_ns: i64, dry_run: bool) !Result {
    s.db.exec("BEGIN IMMEDIATE") catch return .{ .refused = "the database is busy: another process is writing to it" };
    var done = false;
    defer if (!done) s.rollback();
    const todo = switch (try pending(s, arena, all)) {
        .refused => |why| return .{ .refused = why },
        .todo => |t| t,
    };
    const out = try arena.alloc(Applied, todo.len);
    var page: std.heap.ArenaAllocator = .init(gpa);
    defer page.deinit();
    for (todo, out) |m, *o| {
        o.* = .{ .name = m.name, .table = m.table };
        if (s.isMemory(m.table) or s.isMemory(m.to orelse m.table))
            return .{ .refused = try std.fmt.allocPrint(arena, "migration \"{s}\": records in memory are gone after a restart and need none", .{m.name}) };
        var failed: []const u8 = "";
        apply(s, &page, arena, m, o, &failed) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return .{ .refused = try std.fmt.allocPrint(arena, "migration \"{s}\" failed on {s} \"{s}\": {s}; nothing was changed", .{ m.name, m.table, failed, @errorName(err) }) },
        };
        s.db.run("INSERT INTO migrations (name, applied_ns) VALUES (?, ?)", .{ m.name, now_ns }) catch return error.StoreFailed;
    }
    if (dry_run) return .{ .applied = out };
    // Uncommitted plans hold records as they were: committing one would bring the old
    // shape back. Negative: also for a job that was to commit it.
    if (todo.len > 0) s.db.exec("UPDATE plans SET expires_ns = -1 WHERE used = 0") catch return error.StoreFailed;
    try s.commit();
    done = true;
    s.migrations = try s.migrationCount();
    return .{ .applied = out };
}

fn apply(s: *Store, page: *std.heap.ArenaAllocator, arena: std.mem.Allocator, m: Migration, o: *Applied, failed: *[]const u8) !void {
    const to = m.to orelse m.table;
    const moves = !std.mem.eql(u8, to, m.table);
    const version = try s.nextVersion();
    var after: []const u8 = "";
    var first = true;
    while (true) {
        _ = page.reset(.retain_capacity);
        const a = page.allocator();
        const Row = struct { id: []const u8, body: []const u8 };
        var rows: std.ArrayList(Row) = .empty;
        {
            var st = s.db.prepare(if (first)
                "SELECT id, body FROM records WHERE tbl = ? AND id >= ? ORDER BY id LIMIT ?"
            else
                "SELECT id, body FROM records WHERE tbl = ? AND id > ? ORDER BY id LIMIT ?") catch return error.StoreFailed;
            defer st.deinit();
            st.bindAll(.{ m.table, after, @as(i64, page_size) }) catch return error.StoreFailed;
            while (st.step() catch return error.StoreFailed) try rows.append(a, .{ .id = (try st.text(a, 0)) orelse "", .body = (try st.text(a, 1)) orelse "" });
        }
        first = false;
        for (rows.items) |r| {
            errdefer failed.* = arena.dupe(u8, r.id) catch "";
            o.read += 1;
            const new = (try m.change(m.ctx, a, r.id, r.body)) orelse {
                s.db.run("DELETE FROM records WHERE tbl = ? AND id = ?", .{ m.table, r.id }) catch return error.StoreFailed;
                o.deleted += 1;
                continue;
            };
            if (moves) {
                if (try s.version(to, r.id) != 0) return error.IdTaken;
                s.db.run("UPDATE records SET tbl = ?, version = ?, body = ? WHERE tbl = ? AND id = ?", .{ to, version, new, m.table, r.id }) catch return error.StoreFailed;
            } else {
                if (std.mem.eql(u8, new, r.body)) continue;
                s.db.run("UPDATE records SET version = ?, body = ? WHERE tbl = ? AND id = ?", .{ version, new, m.table, r.id }) catch return error.StoreFailed;
            }
            o.changed += 1;
        }
        if (rows.items.len < page_size) return;
        after = try arena.dupe(u8, rows.items[rows.items.len - 1].id);
    }
}

const testing = std.testing;

const test_changes = struct {
    fn wrap(_: ?*const anyopaque, arena: std.mem.Allocator, _: []const u8, record: []const u8) anyerror!?[]const u8 {
        return try std.fmt.allocPrint(arena, "[{s}]", .{record});
    }
    fn dropOdd(_: ?*const anyopaque, _: std.mem.Allocator, id: []const u8, record: []const u8) anyerror!?[]const u8 {
        return if (id[id.len - 1] % 2 == 1) null else record;
    }
    fn failOn300(_: ?*const anyopaque, _: std.mem.Allocator, id: []const u8, record: []const u8) anyerror!?[]const u8 {
        return if (std.mem.eql(u8, id, "0300")) error.BadRecord else record;
    }
    const one: Migration = .{ .name = "one", .table = "t", .change = wrap };
    const two: Migration = .{ .name = "two", .table = "t", .to = "u", .change = dropOdd };
    const three: Migration = .{ .name = "three", .table = "u", .change = wrap };
    const bad: Migration = .{ .name = "bad", .table = "t", .change = failOn300 };

    fn fill(s: *Store) !void {
        for (0..600) |i| {
            var buf: [8]u8 = undefined;
            try s.put("t", try std.fmt.bufPrint(&buf, "{d:0>4}", .{i}), "1");
        }
    }
    fn count(s: *Store, table: []const u8, body: []const u8) !i64 {
        var st = try s.db.prepare("SELECT count(*) FROM records WHERE tbl = ? AND body = ?");
        defer st.deinit();
        try st.bindAll(.{ table, body });
        _ = try st.step();
        return st.int(0);
    }
};

test "migrations: each once, in order, across pages; a table move; new versions" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t = test_changes;
    var s = try Store.open(":memory:");
    defer s.close();
    try t.fill(&s);
    const before = try s.version("t", "0004");

    const dry = try run(&s, testing.allocator, arena, &.{ t.one, t.two }, 1, true);
    try testing.expectEqual(@as(usize, 300), dry.applied[1].deleted);
    try testing.expectEqual(@as(i64, 600), try t.count(&s, "t", "1"));

    const r = try run(&s, testing.allocator, arena, &.{ t.one, t.two }, 1, false);
    try testing.expectEqual(@as(usize, 2), r.applied.len);
    try testing.expectEqual(Applied{ .name = "one", .table = "t", .read = 600, .changed = 600 }, r.applied[0]);
    try testing.expectEqual(Applied{ .name = "two", .table = "t", .read = 600, .changed = 300, .deleted = 300 }, r.applied[1]);
    try testing.expectEqual(@as(i64, 300), try t.count(&s, "u", "[1]"));
    try testing.expectEqual(@as(usize, 300), try s.recordCount());
    try testing.expect(try s.version("u", "0004") > before);

    // Again: nothing. One more: only that one. The oldest dropped: still fine.
    try testing.expectEqual(@as(usize, 0), (try run(&s, testing.allocator, arena, &.{ t.one, t.two }, 2, false)).applied.len);
    try testing.expectEqual(@as(usize, 1), (try run(&s, testing.allocator, arena, &.{ t.one, t.two, t.three }, 3, false)).applied.len);
    try testing.expectEqual(@as(usize, 0), (try run(&s, testing.allocator, arena, &.{ t.two, t.three }, 4, false)).applied.len);
    try testing.expectEqual(@as(i64, 300), try t.count(&s, "u", "[[1]]"));
}

test "migrations: a failure changes nothing; lists that do not fit are refused" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const t = test_changes;
    var s = try Store.open(":memory:");
    defer s.close();
    try t.fill(&s);
    const refused = struct {
        fn f(st: *Store, a: std.mem.Allocator, list: []const Migration, why: []const u8) !void {
            const r = try run(st, testing.allocator, a, list, 1, false);
            if (std.mem.indexOf(u8, r.refused, why) == null) {
                std.debug.print("got: {s}\n", .{r.refused});
                return error.TestUnexpectedResult;
            }
        }
    }.f;
    try refused(&s, arena, &.{ t.one, t.bad }, "\"bad\" failed on t \"0300\": BadRecord");
    try testing.expectEqual(@as(i64, 600), try t.count(&s, "t", "1"));
    try refused(&s, arena, &.{ t.one, t.one }, "two migrations are named");
    try s.put("u", "0002", "taken");
    try refused(&s, arena, &.{t.two}, "\"0002\": IdTaken");

    _ = try run(&s, testing.allocator, arena, &.{t.one}, 1, false);
    try refused(&s, arena, &.{}, "does not know");
    try refused(&s, arena, &.{t.three}, "does not know");
    try refused(&s, arena, &.{ t.three, t.one }, "at the end");
    try s.begin();
    s.rollback();
}

test "migrations: a server that was running when its database was migrated stops answering" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/m.sqlite", .{tmp.sub_path}, 0);
    var old = try Store.open(path);
    defer old.close();
    try old.begin();
    try old.put("t", "a", "1");
    try old.commit();
    var new = try Store.open(path);
    defer new.close();
    _ = try run(&new, testing.allocator, arena_state.allocator(), &.{test_changes.one}, 1, false);
    try testing.expectError(error.StoreFailed, old.begin());
    try new.begin();
    try new.commit();
}
