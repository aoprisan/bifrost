//! `bifrost new op <name>`: the text of a new op file, its replay fixture, and the
//! registry edit. Pure functions; `main.zig` does the I/O.

const std = @import("std");

/// The marker line in an app's `ops.zig` above which new imports go.
pub const marker = "// bifrost: new ops go above this line";

/// Dotted lowercase segments, at least two: `invoice.void`, `customer.merge_into`
/// (rule op-name, as `bf.op` enforces it).
pub fn validName(name: []const u8) bool {
    var it = std.mem.splitScalar(u8, name, '.');
    var segments: usize = 0;
    while (it.next()) |seg| {
        segments += 1;
        if (seg.len == 0 or !std.ascii.isLower(seg[0])) return false;
        for (seg) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_')) return false;
    }
    return segments >= 2;
}

/// File stem for an op: dots become underscores (`invoice.void` → `invoice_void`).
pub fn stem(arena: std.mem.Allocator, name: []const u8) ![]u8 {
    const s = try arena.dupe(u8, name);
    std.mem.replaceScalar(u8, s, '.', '_');
    return s;
}

/// The op file: declaration, handler, a plan-mode test and a test that replays the
/// fixture. It compiles and passes as generated; the TODOs are the author's to fill.
pub fn opSource(arena: std.mem.Allocator, name: []const u8, file_stem: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\//! {[name]s}: TODO say in one line what this op does.
        \\
        \\const std = @import("std");
        \\const bf = @import("bifrost");
        \\const ops = @import("../ops.zig");
        \\
        \\pub const Op = bf.op(.{{
        \\    .name = "{[name]s}",
        \\    .doc = "TODO: one paragraph for a caller agent: what this does, when to call it, what it changes.",
        \\    .effects = &.{{.write}},
        \\    .idempotency = .key_required,
        \\    .Input = struct {{}},
        \\    .Output = struct {{}},
        \\    .Errors = error{{}},
        \\}});
        \\
        \\/// Read and write only through `ctx`; never import std.fs, std.net or std.http here.
        \\pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {{
        \\    _ = ctx;
        \\    _ = in;
        \\    return .{{}};
        \\}}
        \\
        \\test "{[name]s}: plan mode applies nothing" {{
        \\    var h = try bf.testing.Harness(ops.all).init(std.testing.allocator);
        \\    defer h.deinit();
        \\    const before = try h.recordCount();
        \\    const r = try h.call(Op.name, Op.Input{{}}, .{{ .mode = .plan, .key = "plan-test" }});
        \\    try std.testing.expectEqual(@as(u16, 200), r.status);
        \\    try std.testing.expectEqual(before, try h.recordCount());
        \\}}
        \\
        \\test "{[name]s}: replay fixture" {{
        \\    var h = try bf.testing.Harness(ops.all).init(std.testing.allocator);
        \\    defer h.deinit();
        \\    try h.replay(@embedFile("../fixtures/{[stem]s}.json"));
        \\}}
        \\
    , .{ .name = name, .stem = file_stem });
}

/// The replay fixture: plan, commit, then the same call again, which replays.
pub fn fixtureSource(arena: std.mem.Allocator, name: []const u8) ![]u8 {
    return std.fmt.allocPrint(arena,
        \\{{
        \\  "calls": [
        \\    {{ "op": "{[name]s}", "mode": "plan", "key": "fixture-1", "input": {{}}, "expect": {{ "status": 200, "code": null }} }},
        \\    {{ "op": "{[name]s}", "mode": "commit", "expect": {{ "status": 200, "code": null }} }},
        \\    {{ "op": "{[name]s}", "key": "fixture-1", "input": {{}}, "expect": {{ "status": 200, "code": null, "replayed": true }} }}
        \\  ]
        \\}}
        \\
    , .{ .name = name });
}

pub const RegistryError = error{ NoMarker, AlreadyRegistered, OutOfMemory };

/// `ops_src` with `@import("ops/<stem>.zig"),` inserted above the marker line, at
/// the marker's indentation.
pub fn register(arena: std.mem.Allocator, ops_src: []const u8, file_stem: []const u8) RegistryError![]u8 {
    const import = try std.fmt.allocPrint(arena, "@import(\"ops/{s}.zig\"),", .{file_stem});
    if (std.mem.indexOf(u8, ops_src, import) != null) return error.AlreadyRegistered;
    const at = std.mem.indexOf(u8, ops_src, marker) orelse return error.NoMarker;
    const line_start = if (std.mem.lastIndexOfScalar(u8, ops_src[0..at], '\n')) |nl| nl + 1 else 0;
    const indent = ops_src[line_start..at];
    return std.mem.concat(arena, u8, &.{ ops_src[0..line_start], indent, import, "\n", ops_src[line_start..] });
}

const testing = std.testing;

test validName {
    try testing.expect(validName("invoice.void"));
    try testing.expect(validName("customer.merge_into"));
    try testing.expect(validName("a.b.c2"));
    try testing.expect(!validName("invoice"));
    try testing.expect(!validName("Invoice.void"));
    try testing.expect(!validName("invoice..void"));
    try testing.expect(!validName("invoice.void-now"));
    try testing.expect(!validName("invoice.2void"));
}

test register {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src =
        \\pub const all = .{
        \\    @import("ops/a_b.zig"),
        \\    // bifrost: new ops go above this line
        \\};
        \\
    ;
    const out = try register(a, src, "invoice_void");
    try testing.expectEqualStrings(
        \\pub const all = .{
        \\    @import("ops/a_b.zig"),
        \\    @import("ops/invoice_void.zig"),
        \\    // bifrost: new ops go above this line
        \\};
        \\
    , out);
    try testing.expectError(error.AlreadyRegistered, register(a, out, "invoice_void"));
    try testing.expectError(error.NoMarker, register(a, "pub const all = .{};", "x_y"));
}

test "generated sources mention the op and its fixture" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const src = try opSource(a, "invoice.void", "invoice_void");
    try testing.expect(std.mem.indexOf(u8, src, ".name = \"invoice.void\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "../fixtures/invoice_void.json") != null);
    const fx = try fixtureSource(a, "invoice.void");
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, fx, .{});
    try testing.expectEqual(@as(usize, 3), v.object.get("calls").?.array.items.len);
}
