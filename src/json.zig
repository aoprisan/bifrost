//! Input and output types for JSON whose shape the op does not fix.

const std = @import("std");
const schema = @import("schema.zig");

/// Any JSON value, kept as it is: a document a client stores and reads back whole
/// (`garden: bf.Json`). Its schema is `{}`; `value` is the parsed JSON.
pub const Json = struct {
    value: std.json.Value,

    pub const json_schema = "{}";

    pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Json {
        return .{ .value = try std.json.Value.jsonParse(arena, source, options) };
    }

    pub fn jsonParseFromValue(_: std.mem.Allocator, source: std.json.Value, _: std.json.ParseOptions) !Json {
        return .{ .value = source };
    }

    pub fn jsonStringify(self: Json, jw: anytype) !void {
        try jw.write(self.value);
    }

    /// Parse `text` (JSON) into a `Json`.
    pub fn parse(arena: std.mem.Allocator, text: []const u8) !Json {
        return .{ .value = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) };
    }
};

/// A member that may be absent, null or a value, three different things: a PATCH
/// input where `"home": null` clears the field and no `home` leaves it alone. Declare
/// it with a default, `home: bf.Maybe(Home) = .absent`. Its schema is `T` or null.
pub fn Maybe(comptime T: type) type {
    return union(enum) {
        absent,
        null,
        value: T,

        const Self = @This();
        pub const MaybeChild = T;
        pub const json_schema = "{\"anyOf\":[" ++ schema.schemaOf(T) ++ ",{\"type\":\"null\"}]}";

        pub fn jsonParse(arena: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Self {
            const v = try std.json.Value.jsonParse(arena, source, options);
            return jsonParseFromValue(arena, v, options);
        }

        pub fn jsonParseFromValue(arena: std.mem.Allocator, source: std.json.Value, options: std.json.ParseOptions) !Self {
            if (source == .null) return .null;
            return .{ .value = try std.json.parseFromValueLeaky(T, arena, source, options) };
        }

        /// Written as null when absent: keep an absent member out of outputs.
        pub fn jsonStringify(self: Self, jw: anytype) !void {
            switch (self) {
                .absent, .null => try jw.write(null),
                .value => |v| try jw.write(v),
            }
        }
    };
}

test "Json and Maybe" {
    var state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const In = struct { doc: Json, home: Maybe([]const u8) = .absent };
    const a = try std.json.parseFromSliceLeaky(In, arena, "{\"doc\":[1,{\"x\":true}]}", .{});
    try std.testing.expect(a.home == .absent);
    try std.testing.expectEqualStrings("[1,{\"x\":true}]", try std.json.Stringify.valueAlloc(arena, a.doc, .{}));
    const b = try std.json.parseFromSliceLeaky(In, arena, "{\"doc\":null,\"home\":null}", .{});
    try std.testing.expect(b.home == .null);
    const c = try std.json.parseFromSliceLeaky(In, arena, "{\"doc\":1,\"home\":\"x\"}", .{});
    try std.testing.expectEqualStrings("x", c.home.value);
    try std.testing.expectEqualStrings("{\"anyOf\":[{\"type\":\"string\"},{\"type\":\"null\"}]}", Maybe([]const u8).json_schema);
}
