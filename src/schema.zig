//! Comptime JSON Schema (draft 2020-12) generation from Zig types.
//!
//! Call as `comptime schemaOf(T)`. Structs become closed objects
//! (`additionalProperties: false`); fields without a default and not optional are
//! `required`. Unsupported types are a compile error naming the type.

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
            .optional => |o| schemaOf(o.child),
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
            .@"struct" => |st| blk: {
                var props: []const u8 = "";
                var required: []const u8 = "";
                for (st.field_names, st.field_types, st.field_attrs, 0..) |n, ft, fa, i| {
                    props = props ++ (if (i > 0) "," else "") ++ "\"" ++ n ++ "\":" ++ schemaOf(ft);
                    const is_optional = @typeInfo(ft) == .optional;
                    if (fa.default_value_ptr == null and !is_optional) {
                        required = required ++ (if (required.len > 0) "," else "") ++ "\"" ++ n ++ "\"";
                    }
                }
                break :blk "{\"type\":\"object\",\"properties\":{" ++ props ++
                    "},\"required\":[" ++ required ++ "],\"additionalProperties\":false}";
            },
            else => @compileError("bifrost: no JSON Schema for type " ++ @typeName(T)),
        };
    }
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

test "schema is valid JSON" {
    const In = struct { a: u32, b: []const []const u8 };
    const s = comptime schemaOf(In);
    const parsed = try std.json.parseFromSlice(std.json.Value, testing.allocator, s, .{});
    defer parsed.deinit();
}
