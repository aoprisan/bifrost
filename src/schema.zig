//! Comptime JSON Schema (draft 2020-12) generation from Zig types.
//!
//! Call as `comptime schemaOf(T)`. Structs become closed objects
//! (`additionalProperties: false`); fields without a default and not optional are
//! `required`; optionals also accept `null`. Unsupported types are a compile error
//! naming the type.
//!
//! A struct may bound its fields with a `constraints` declaration, e.g.
//! `pub const constraints = .{ .name = .{ .min_len = 1, .max_len = 200 }, .limit = .{ .min = 1, .max = 50 } };`
//! (see `Constraint`). Bounds appear in the schema (`minLength`, `maximum`, ...) and
//! `check` enforces them.

const std = @import("std");

pub fn schemaOf(comptime T: type) []const u8 {
    comptime {
        switch (@typeInfo(T)) {
            .@"struct", .@"enum", .@"union", .@"opaque" => if (@hasDecl(T, "json_schema")) return T.json_schema,
            else => {},
        }
        return switch (@typeInfo(T)) {
            .bool => "{\"type\":\"boolean\"}",
            .int => "{\"type\":\"integer\"}",
            .float => "{\"type\":\"number\"}",
            .optional => |o| "{\"anyOf\":[" ++ schemaOf(o.child) ++ ",{\"type\":\"null\"}]}",
            .@"enum" => |e| blk: {
                var s: []const u8 = "{\"type\":\"string\",\"enum\":[";
                for (e.field_names, 0..) |n, i| {
                    s = s ++ (if (i > 0) "," else "") ++ "\"" ++ n ++ "\"";
                }
                break :blk s ++ "]}";
            },
            .pointer => |p| blk: {
                if (p.size != .slice) @compileError("bifrost: unsupported pointer type " ++ @typeName(T));
                if (p.child == u8) break :blk "{\"type\":\"string\"}";
                break :blk "{\"type\":\"array\",\"items\":" ++ schemaOf(p.child) ++ "}";
            },
            .@"struct" => objectSchema(T, &.{}),
            else => @compileError("bifrost: no JSON Schema for type " ++ @typeName(T)),
        };
    }
}

/// Bounds on one struct field, declared in the struct's `constraints`.
/// `min_len`/`max_len` count Unicode code points of a string; `min`/`max` bound an
/// integer; `min_items`/`max_items` bound an array. On an optional field they apply to
/// the value when it is not null.
pub const Constraint = struct {
    min_len: ?usize = null,
    max_len: ?usize = null,
    min: ?i64 = null,
    max: ?i64 = null,
    min_items: ?usize = null,
    max_items: ?usize = null,
};

/// The `Constraint` of field `name` of struct `S`. Naming a field `S` lacks in
/// `S.constraints` is a compile error (rule constraint-unknown-field).
pub fn constraintOf(comptime S: type, comptime name: []const u8) Constraint {
    comptime {
        if (!@hasDecl(S, "constraints")) return .{};
        const C = @TypeOf(S.constraints);
        for (@typeInfo(C).@"struct".field_names) |n| if (!@hasField(S, n))
            @compileError("bifrost: " ++ @typeName(S) ++ ".constraints names \"" ++ n ++ "\", which is not a field (rule constraint-unknown-field)");
        if (!@hasField(C, name)) return .{};
        const given = @field(S.constraints, name);
        var out: Constraint = .{};
        for (@typeInfo(@TypeOf(given)).@"struct".field_names) |k| {
            if (!@hasField(Constraint, k))
                @compileError("bifrost: " ++ @typeName(S) ++ ".constraints." ++ name ++ " has unknown bound \"" ++ k ++ "\"; allowed: min_len, max_len, min, max, min_items, max_items (rule constraint-unknown-bound)");
            @field(out, k) = @field(given, k);
        }
        return out;
    }
}

fn keywords(comptime c: Constraint) []const u8 {
    comptime {
        var out: []const u8 = "";
        if (c.min_len) |v| out = out ++ std.fmt.comptimePrint(",\"minLength\":{d}", .{v});
        if (c.max_len) |v| out = out ++ std.fmt.comptimePrint(",\"maxLength\":{d}", .{v});
        if (c.min) |v| out = out ++ std.fmt.comptimePrint(",\"minimum\":{d}", .{v});
        if (c.max) |v| out = out ++ std.fmt.comptimePrint(",\"maximum\":{d}", .{v});
        if (c.min_items) |v| out = out ++ std.fmt.comptimePrint(",\"minItems\":{d}", .{v});
        if (c.max_items) |v| out = out ++ std.fmt.comptimePrint(",\"maxItems\":{d}", .{v});
        return out;
    }
}

/// `schemaOf(T)` with the bounds of `c` added (inside the non-null branch of an optional).
fn boundedSchema(comptime T: type, comptime c: Constraint) []const u8 {
    comptime {
        const k = keywords(c);
        if (k.len == 0) return schemaOf(T);
        if (@typeInfo(T) == .optional) return "{\"anyOf\":[" ++ boundedSchema(@typeInfo(T).optional.child, c) ++ ",{\"type\":\"null\"}]}";
        const base = schemaOf(T);
        return base[0 .. base.len - 1] ++ k ++ "}";
    }
}

/// An extra property for `objectSchema`, e.g. a transport-level argument.
pub const Extra = struct { name: []const u8, schema: []const u8, required: bool = true };

/// The closed object schema of struct `T`, plus `extra` properties. Used for MCP tool
/// inputs, which carry `idempotency_key` beside the operation's own input.
pub fn objectSchema(comptime T: type, comptime extra: []const Extra) []const u8 {
    return comptime objectSchemaSkipping(T, extra, null);
}

/// `objectSchema` without field `skip` (e.g. an output's `next_cursor`, which goes in
/// the envelope rather than in `data`).
pub fn objectSchemaSkipping(comptime T: type, comptime extra: []const Extra, comptime skip: ?[]const u8) []const u8 {
    comptime {
        const st = @typeInfo(T).@"struct";
        var props: []const u8 = "";
        var required: []const u8 = "";
        for (st.field_names, st.field_types, st.field_attrs) |n, ft, fa| {
            if (skip) |k| if (std.mem.eql(u8, k, n)) continue;
            props = props ++ (if (props.len > 0) "," else "") ++ "\"" ++ n ++ "\":" ++ boundedSchema(ft, constraintOf(T, n));
            if (fa.default_value_ptr == null and @typeInfo(ft) != .optional)
                required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ n ++ "\"";
        }
        for (extra) |e| {
            props = props ++ (if (props.len > 0) "," else "") ++ "\"" ++ e.name ++ "\":" ++ e.schema;
            if (e.required) required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ e.name ++ "\"";
        }
        return "{\"type\":\"object\",\"properties\":{" ++ props ++
            "},\"required\":[" ++ required ++ "],\"additionalProperties\":false}";
    }
}

/// The first place a JSON value breaks a type's schema.
pub const Violation = struct {
    /// JSON Pointer (RFC 6901) of the offending member, `""` for the whole document.
    path: []const u8,
    detail: []const u8,
};

/// Check `value` against `schemaOf(T)` and return the first violation, if any.
/// Members missing from an object whose field is optional are set to `null` in place,
/// so `std.json.parseFromValueLeaky(T, ...)` accepts what the schema accepts.
/// Types that provide their own `json_schema` are not inspected.
pub fn check(comptime T: type, arena: std.mem.Allocator, value: *std.json.Value) error{OutOfMemory}!?Violation {
    return checkAt(T, arena, value, "");
}

fn violation(arena: std.mem.Allocator, path: []const u8, comptime fmt: []const u8, args: anytype) error{OutOfMemory}!?Violation {
    return .{ .path = path, .detail = try std.fmt.allocPrint(arena, fmt, args) };
}

/// `base` + `/` + `token`, escaped per RFC 6901.
fn child(arena: std.mem.Allocator, base: []const u8, token: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(arena, base);
    try out.append(arena, '/');
    for (token) |c| switch (c) {
        '~' => try out.appendSlice(arena, "~0"),
        '/' => try out.appendSlice(arena, "~1"),
        else => try out.append(arena, c),
    };
    return out.items;
}

fn typeName(v: std.json.Value) []const u8 {
    return switch (v) {
        .null => "null",
        .bool => "a boolean",
        .integer, .float, .number_string => "a number",
        .string => "a string",
        .array => "an array",
        .object => "an object",
    };
}

fn checkAt(comptime T: type, arena: std.mem.Allocator, value: *std.json.Value, path: []const u8) error{OutOfMemory}!?Violation {
    return checkBounded(T, .{}, arena, value, path);
}

fn checkBounds(comptime c: Constraint, arena: std.mem.Allocator, value: std.json.Value, path: []const u8) error{OutOfMemory}!?Violation {
    switch (value) {
        .string => |s| {
            const n = std.unicode.utf8CountCodepoints(s) catch s.len;
            if (c.min_len) |m| if (n < m) return violation(arena, path, "must be at least {d} characters, got {d}", .{ m, n });
            if (c.max_len) |m| if (n > m) return violation(arena, path, "must be at most {d} characters, got {d}", .{ m, n });
        },
        .integer => |n| {
            if (c.min) |m| if (n < m) return violation(arena, path, "must be at least {d}, got {d}", .{ m, n });
            if (c.max) |m| if (n > m) return violation(arena, path, "must be at most {d}, got {d}", .{ m, n });
        },
        .array => |a| {
            if (c.min_items) |m| if (a.items.len < m) return violation(arena, path, "must have at least {d} items, got {d}", .{ m, a.items.len });
            if (c.max_items) |m| if (a.items.len > m) return violation(arena, path, "must have at most {d} items, got {d}", .{ m, a.items.len });
        },
        else => {},
    }
    return null;
}

fn checkBounded(comptime T: type, comptime c: Constraint, arena: std.mem.Allocator, value: *std.json.Value, path: []const u8) error{OutOfMemory}!?Violation {
    if (try checkType(T, c, arena, value, path)) |v| return v;
    if (value.* == .null) return null;
    return checkBounds(c, arena, value.*, path);
}

fn checkType(comptime T: type, comptime c: Constraint, arena: std.mem.Allocator, value: *std.json.Value, path: []const u8) error{OutOfMemory}!?Violation {
    switch (@typeInfo(T)) {
        // `bf.Maybe(T)`: null, or a `T`.
        .@"union" => if (@hasDecl(T, "MaybeChild")) {
            if (value.* == .null) return null;
            return checkType(T.MaybeChild, c, arena, value, path);
        },
        else => {},
    }
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => if (@hasDecl(T, "json_schema")) return null,
        else => {},
    }
    switch (@typeInfo(T)) {
        .bool => if (value.* != .bool) return violation(arena, path, "expected a boolean, got {s}", .{typeName(value.*)}),
        .int => switch (value.*) {
            .integer => |n| if (std.math.cast(T, n) == null)
                return violation(arena, path, "{d} is out of range for {s}", .{ n, @typeName(T) }),
            .number_string, .float => return violation(arena, path, "expected an integer in range for {s}", .{@typeName(T)}),
            else => return violation(arena, path, "expected an integer, got {s}", .{typeName(value.*)}),
        },
        .float => switch (value.*) {
            .integer, .float, .number_string => {},
            else => return violation(arena, path, "expected a number, got {s}", .{typeName(value.*)}),
        },
        .optional => |o| if (value.* != .null) return checkType(o.child, c, arena, value, path),
        .@"enum" => |e| {
            if (value.* != .string) return violation(arena, path, "expected a string, got {s}", .{typeName(value.*)});
            inline for (e.field_names) |n| if (std.mem.eql(u8, value.string, n)) return null;
            return violation(arena, path, "\"{s}\" is not one of {s}", .{ value.string, comptime enumList(e.field_names) });
        },
        .pointer => |p| {
            if (p.child == u8) {
                if (value.* != .string) return violation(arena, path, "expected a string, got {s}", .{typeName(value.*)});
                return null;
            }
            if (value.* != .array) return violation(arena, path, "expected an array, got {s}", .{typeName(value.*)});
            for (value.array.items, 0..) |*item, i| {
                const at = try child(arena, path, try std.fmt.allocPrint(arena, "{d}", .{i}));
                if (try checkAt(p.child, arena, item, at)) |v| return v;
            }
        },
        .@"struct" => |st| {
            if (value.* != .object) return violation(arena, path, "expected an object, got {s}", .{typeName(value.*)});
            const obj = &value.object;
            for (obj.keys()) |key| {
                const known = inline for (st.field_names) |n| {
                    if (std.mem.eql(u8, key, n)) break true;
                } else false;
                if (!known) return violation(arena, try child(arena, path, key), "unknown field \"{s}\"; allowed: {s}", .{ key, comptime enumList(st.field_names) });
            }
            inline for (st.field_names, st.field_types, st.field_attrs) |n, ft, fa| {
                if (obj.getPtr(n)) |member| {
                    if (try checkBounded(ft, comptime constraintOf(T, n), arena, member, try child(arena, path, n))) |v| return v;
                } else if (fa.default_value_ptr == null) {
                    if (@typeInfo(ft) == .optional) {
                        try obj.put(arena, n, .null);
                    } else {
                        return violation(arena, try child(arena, path, n), "required field \"{s}\" is missing", .{n});
                    }
                }
            }
        },
        else => {},
    }
    return null;
}

fn enumList(comptime names: []const [:0]const u8) []const u8 {
    var s: []const u8 = "";
    for (names, 0..) |n, i| s = s ++ (if (i > 0) ", " else "") ++ n;
    return s;
}

const testing = std.testing;

test "scalars" {
    try testing.expectEqualStrings("{\"type\":\"boolean\"}", comptime schemaOf(bool));
    try testing.expectEqualStrings("{\"type\":\"integer\"}", comptime schemaOf(u64));
    try testing.expectEqualStrings("{\"type\":\"string\"}", comptime schemaOf([]const u8));
}

test "struct is closed and lists required fields" {
    const Currency = enum { EUR, RON, USD };
    const Line = struct { description: []const u8, amount_cents: u64 };
    const In = struct {
        customer_id: []const u8,
        lines: []const Line,
        currency: Currency = .EUR,
        note: ?[]const u8,
    };
    const s = comptime schemaOf(In);
    try testing.expect(std.mem.indexOf(u8, s, "\"additionalProperties\":false") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"required\":[\"customer_id\",\"lines\"]") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"enum\":[\"EUR\",\"RON\",\"USD\"]") != null);
}

test "optionals accept null" {
    try testing.expectEqualStrings("{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"null\"}]}", comptime schemaOf(?[]const u8));
}

test "schema is valid JSON" {
    const In = struct { a: u32, b: []const []const u8 };
    const s = comptime schemaOf(In);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
    defer parsed.deinit();
}

fn expectViolation(comptime T: type, json: []const u8, path: ?[]const u8) !void {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var v = try std.json.parseFromSliceLeaky(std.json.Value, arena, json, .{});
    const got = try check(T, arena, &v);
    if (path) |p| {
        try testing.expectEqualStrings(p, got.?.path);
    } else {
        try testing.expect(got == null);
        _ = try std.json.parseFromValueLeaky(T, arena, v, .{ .ignore_unknown_fields = false });
    }
}

test "check reports the first bad member as a JSON Pointer" {
    const Currency = enum { EUR, RON };
    const Line = struct { description: []const u8, amount_cents: u64 };
    const In = struct { customer_id: []const u8, lines: []const Line, currency: Currency = .EUR, note: ?[]const u8 };

    try expectViolation(In, "{\"customer_id\":\"c\",\"lines\":[]}", null);
    try expectViolation(In, "[]", "");
    try expectViolation(In, "{\"lines\":[]}", "/customer_id");
    try expectViolation(In, "{\"customer_id\":\"c\",\"lines\":[],\"a/b~\":1}", "/a~1b~0");
    try expectViolation(In, "{\"customer_id\":\"c\",\"lines\":[{\"description\":\"x\",\"amount_cents\":1},{\"description\":\"y\",\"amount_cents\":-5}]}", "/lines/1/amount_cents");
    try expectViolation(In, "{\"customer_id\":\"c\",\"lines\":[],\"currency\":\"GBP\"}", "/currency");
    try expectViolation(In, "{\"customer_id\":7,\"lines\":[]}", "/customer_id");
    try expectViolation(In, "{\"customer_id\":\"c\",\"lines\":[],\"note\":null}", null);
}

test "constraints bound fields in the schema and in check" {
    const In = struct {
        name: []const u8,
        limit: u32 = 20,
        tags: []const []const u8 = &.{},
        note: ?[]const u8 = null,
        pub const constraints = .{
            .name = .{ .min_len = 1, .max_len = 3 },
            .limit = .{ .min = 1, .max = 50 },
            .tags = .{ .max_items = 1 },
            .note = .{ .max_len = 2 },
        };
    };
    const s = comptime schemaOf(In);
    try testing.expect(std.mem.indexOf(u8, s, "\"name\":{\"type\":\"string\",\"minLength\":1,\"maxLength\":3}") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"limit\":{\"type\":\"integer\",\"minimum\":1,\"maximum\":50}") != null);
    try testing.expect(std.mem.indexOf(u8, s, "\"note\":{\"anyOf\":[{\"type\":\"string\",\"maxLength\":2},{\"type\":\"null\"}]}") != null);
    try expectViolation(In, "{\"name\":\"ăbc\"}", null);
    try expectViolation(In, "{\"name\":\"\"}", "/name");
    try expectViolation(In, "{\"name\":\"abcd\"}", "/name");
    try expectViolation(In, "{\"name\":\"a\",\"limit\":51}", "/limit");
    try expectViolation(In, "{\"name\":\"a\",\"limit\":0}", "/limit");
    try expectViolation(In, "{\"name\":\"a\",\"tags\":[\"x\",\"y\"]}", "/tags");
    try expectViolation(In, "{\"name\":\"a\",\"note\":\"abc\"}", "/note");
    try expectViolation(In, "{\"name\":\"a\",\"note\":null}", null);
}
