//! Queries over a table's records (`Tx.select`, `Ctx.query`): filter by members, order by
//! one member, page with a cursor; and the indexes a table declares for them.
//!
//! Records are JSON in one table, so an index is a partial SQLite index on
//! `json_extract` of its members. SQLite often prefers the primary key to such an index
//! (it keeps no statistics here), so `chooseIndex` picks one and the SQL names it.

const std = @import("std");
const Allocator = std.mem.Allocator;

pub const Error = error{ StoreFailed, OutOfMemory, InvalidCursor };

pub const Compare = enum {
    eq,
    gt,
    gte,
    lt,
    lte,

    fn sql(c: Compare) []const u8 {
        return switch (c) {
            // IS, so null matches a member that is null or absent.
            .eq => "IS",
            .gt => ">",
            .gte => ">=",
            .lt => "<",
            .lte => "<=",
        };
    }
};

/// One condition: record member `field` compared with `value`, a JSON value (`"\"RO\""`,
/// `3`, `true`, `null`). A null or absent member satisfies only `.eq` null.
pub const Where = struct { field: []const u8, compare: Compare = .eq, value: []const u8 };

/// What to select. Fields are top-level record members.
pub const Select = struct {
    /// All must hold.
    where: []const Where = &.{},
    /// Order by this member, then by id; null: by id. Null or absent members come first
    /// (last when `desc`).
    order_by: ?[]const u8 = null,
    desc: bool = false,
    /// `Rows.next` of the previous page.
    after: ?[]const u8 = null,
    limit: usize,
};

/// An index: the members it covers, in order.
pub const Index = []const []const u8;

/// Every index of one table (`ServeOptions.indexes`).
pub const TableIndexes = struct { table: []const u8, indexes: []const Index };

/// The index of `indexes` that serves `s` best, or null for a scan of the table by id:
/// the longest run of members that `s` compares with `.eq`, and among equals one whose
/// next member is the one `s` orders by.
pub fn chooseIndex(indexes: []const Index, s: Select) ?usize {
    var best: ?usize = null;
    var best_score: usize = 0;
    for (indexes, 0..) |ix, n| {
        var k: usize = 0;
        while (k < ix.len and hasEq(s, ix[k])) k += 1;
        const ordered = if (s.order_by) |o| k < ix.len and std.mem.eql(u8, ix[k], o) else k == ix.len;
        const ranged = k < ix.len and hasRange(s, ix[k]);
        if (k == 0 and !(ordered or ranged)) continue;
        const score = 4 * k + 2 * @as(usize, @intFromBool(ordered)) + @intFromBool(ranged);
        if (score > best_score) {
            best = n;
            best_score = score;
        }
    }
    return best;
}

fn hasEq(s: Select, field: []const u8) bool {
    for (s.where) |w| if (w.compare == .eq and std.mem.eql(u8, w.field, field)) return true;
    return false;
}

fn hasRange(s: Select, field: []const u8) bool {
    for (s.where) |w| if (w.compare != .eq and std.mem.eql(u8, w.field, field)) return true;
    return false;
}

/// Whether `name` can be written into SQL and a JSON path: no quotes, backslashes or
/// control characters.
pub fn validName(name: []const u8) bool {
    if (name.len == 0) return false;
    for (name) |c| if (c < 0x20 or c == '"' or c == '\\' or c == '\'') return false;
    return true;
}

fn writeMember(w: *std.Io.Writer, field: []const u8) !void {
    try w.print("json_extract(body, '$.\"{s}\"')", .{field});
}

/// The prefix of the names of `table`'s indexes.
pub fn indexPrefix(arena: Allocator, table: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "ix:{s}:", .{table});
}

pub fn indexName(arena: Allocator, table: []const u8, ix: Index) Allocator.Error![]const u8 {
    return std.mem.concat(arena, u8, &.{ try indexPrefix(arena, table), try std.mem.join(arena, ",", ix) });
}

/// `CREATE INDEX` for `ix` of `table`; `schema` is `main` or `mem`.
pub fn createIndex(arena: Allocator, schema: []const u8, table: []const u8, ix: Index) Allocator.Error![:0]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    (blk: {
        w.print("CREATE INDEX IF NOT EXISTS {s}.\"{s}\" ON records (", .{ schema, try indexName(arena, table, ix) }) catch |e| break :blk e;
        for (ix) |f| {
            writeMember(w, f) catch |e| break :blk e;
            w.writeAll(", ") catch |e| break :blk e;
        }
        break :blk w.print("id) WHERE tbl = '{s}'", .{table});
    }) catch return error.OutOfMemory;
    return aw.toOwnedSliceSentinel(0);
}

/// Part of a select's result: the parts, in order, are the result.
pub const Part = enum {
    /// The whole result.
    all,
    /// After the cursor, whose member is not null.
    past,
    /// After the cursor's id, among null members.
    nulls_past,
    /// Every null member.
    nulls,
    /// Every member that is not null.
    not_null,
};

/// The parts of the page after `cursor`. Nulls need their own: `(m, id) > (?, ?)` is
/// never true for them.
pub fn parts(s: Select, cursor: ?Cursor) []const Part {
    const c = cursor orelse return &.{.all};
    if (s.order_by == null) return &.{.past};
    const is_null = std.mem.eql(u8, c.value, "null");
    if (s.desc) return if (is_null) &.{.nulls_past} else &.{ .past, .nulls };
    return if (is_null) &.{ .nulls_past, .not_null } else &.{.past};
}

/// The SQL of one part and its parameters, in order: `SELECT id, version, body`.
pub const Statement = struct { sql: []const u8, args: []const []const u8 };

/// `index`: the name of the index to use, or null for the primary key. The last
/// parameter is left for the caller: the limit.
pub fn statement(arena: Allocator, from: []const u8, table: []const u8, index: ?[]const u8, s: Select, part: Part, cursor: ?Cursor) Error!Statement {
    if (!validName(table)) return error.StoreFailed;
    if (s.order_by) |o| if (!validName(o)) return error.StoreFailed;
    for (s.where) |c| if (!validName(c.field)) return error.StoreFailed;
    var aw: std.Io.Writer.Allocating = .init(arena);
    var args: std.ArrayList([]const u8) = .empty;
    write(&aw.writer, arena, &args, from, table, index, s, part, cursor) catch return error.OutOfMemory;
    return .{ .sql = aw.written(), .args = args.items };
}

fn write(w: *std.Io.Writer, arena: Allocator, args: *std.ArrayList([]const u8), from: []const u8, table: []const u8, index: ?[]const u8, s: Select, part: Part, cursor: ?Cursor) !void {
    try w.print("SELECT id, version, body FROM {s}", .{from});
    if (index) |name| try w.print(" INDEXED BY \"{s}\"", .{name});
    // The table is a literal: a partial index is not used for a parameter.
    try w.print(" WHERE tbl = '{s}'", .{table});
    for (s.where) |c| {
        try w.writeAll(" AND ");
        try writeMember(w, c.field);
        try w.print(" {s} json_extract(?, '$')", .{c.compare.sql()});
        try args.append(arena, c.value);
    }
    const past = if (s.desc) "<" else ">";
    switch (part) {
        .all => {},
        .past => if (s.order_by) |o| {
            // The first condition is implied, but it is the one an index can seek to.
            try w.writeAll(" AND ");
            try writeMember(w, o);
            try w.print(" {s}= json_extract(?, '$') AND (", .{past});
            try writeMember(w, o);
            try w.print(", id) {s} (json_extract(?, '$'), ?)", .{past});
            try args.appendSlice(arena, &.{ cursor.?.value, cursor.?.value, cursor.?.id });
        } else {
            try w.print(" AND id {s} ?", .{past});
            try args.append(arena, cursor.?.id);
        },
        .nulls_past, .nulls, .not_null => {
            try w.writeAll(" AND ");
            try writeMember(w, s.order_by.?);
            try w.writeAll(if (part == .not_null) " IS NOT NULL" else " IS NULL");
            if (part == .nulls_past) {
                try w.print(" AND id {s} ?", .{past});
                try args.append(arena, cursor.?.id);
            }
        },
    }
    try w.writeAll(" ORDER BY ");
    if (s.order_by) |o| {
        try writeMember(w, o);
        try w.writeAll(if (s.desc) " DESC, " else ", ");
    }
    try w.print("id{s} LIMIT ?", .{if (s.desc) " DESC" else ""});
}

/// Where a page ended: the last record's id and its order member as JSON ("null" when
/// ordering by id).
pub const Cursor = struct {
    value: []const u8,
    id: []const u8,

    /// Opaque text for `Select.after`. It names the order, so a cursor of another
    /// order is refused.
    pub fn encode(arena: Allocator, s: Select, record: []const u8, id: []const u8) Error![]const u8 {
        var value: std.json.Value = .null;
        if (s.order_by) |o| {
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena, record, .{}) catch return error.StoreFailed;
            if (v == .object) value = v.object.get(o) orelse .null;
        }
        const text = try std.json.Stringify.valueAlloc(arena, .{ s.order_by orelse "", s.desc, value, id }, .{});
        const b64 = std.base64.url_safe_no_pad.Encoder;
        return b64.encode(try arena.alloc(u8, b64.calcSize(text.len)), text);
    }

    pub fn decode(arena: Allocator, s: Select, text: []const u8) Error!Cursor {
        const b64 = std.base64.url_safe_no_pad.Decoder;
        const raw = try arena.alloc(u8, b64.calcSizeForSlice(text) catch return error.InvalidCursor);
        b64.decode(raw, text) catch return error.InvalidCursor;
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{}) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else error.InvalidCursor;
        if (v != .array or v.array.items.len != 4) return error.InvalidCursor;
        const a = v.array.items;
        if (a[0] != .string or a[1] != .bool or a[3] != .string) return error.InvalidCursor;
        if (!std.mem.eql(u8, a[0].string, s.order_by orelse "") or a[1].bool != s.desc) return error.InvalidCursor;
        switch (a[2]) {
            .object, .array => return error.InvalidCursor,
            else => {},
        }
        return .{ .value = try std.json.Stringify.valueAlloc(arena, a[2], .{}), .id = a[3].string };
    }
};

const testing = std.testing;

test "chooseIndex: equality first, then the order, then a range" {
    const ixs = [_]Index{ &.{"state"}, &.{ "country", "at" }, &.{"at"}, &.{ "country", "state", "at" } };
    const eq = struct {
        fn f(field: []const u8) Where {
            return .{ .field = field, .value = "1" };
        }
    }.f;
    try testing.expectEqual(@as(?usize, 0), chooseIndex(&ixs, .{ .where = &.{eq("state")}, .limit = 1 }));
    try testing.expectEqual(@as(?usize, 1), chooseIndex(&ixs, .{ .where = &.{eq("country")}, .order_by = "at", .limit = 1 }));
    try testing.expectEqual(@as(?usize, 3), chooseIndex(&ixs, .{ .where = &.{ eq("state"), eq("country") }, .order_by = "at", .limit = 1 }));
    try testing.expectEqual(@as(?usize, 2), chooseIndex(&ixs, .{ .order_by = "at", .limit = 1 }));
    try testing.expectEqual(@as(?usize, 2), chooseIndex(&ixs, .{ .where = &.{.{ .field = "at", .compare = .gt, .value = "1" }}, .limit = 1 }));
    try testing.expectEqual(@as(?usize, null), chooseIndex(&ixs, .{ .limit = 1 }));
    try testing.expectEqual(@as(?usize, null), chooseIndex(&ixs, .{ .where = &.{eq("name")}, .limit = 1 }));
}

test "cursors: only for the order they were made for" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const by_at: Select = .{ .order_by = "at", .limit = 1 };
    const text = try Cursor.encode(arena, by_at, "{\"at\":\"x\"}", "a");
    const c = try Cursor.decode(arena, by_at, text);
    try testing.expectEqualStrings("\"x\"", c.value);
    try testing.expectEqualStrings("a", c.id);
    try testing.expectError(error.InvalidCursor, Cursor.decode(arena, .{ .order_by = "at", .desc = true, .limit = 1 }, text));
    try testing.expectError(error.InvalidCursor, Cursor.decode(arena, .{ .limit = 1 }, text));
    for ([_][]const u8{ "", "!", "e30", "a", "W10" }) |bad| try testing.expectError(error.InvalidCursor, Cursor.decode(arena, by_at, bad));
}
