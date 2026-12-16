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

/// A `--http "METHOD /path"` request: the binding to scaffold.
pub const Http = struct {
    method: []const u8,
    path: []const u8,
    /// The `{param}` names, in order: each becomes a `[]const u8` input field.
    params: []const []const u8,

    /// GET is read-only; every other method declares a write with an Idempotency-Key.
    pub fn reads(h: Http) bool {
        return std.mem.eql(u8, h.method, "GET");
    }
};

/// Parse `--http "GET /things/{id}"`; null when it is not `METHOD /path` with one of
/// GET, POST, PUT, PATCH, DELETE and well-formed `{param}` segments.
pub fn parseHttp(arena: std.mem.Allocator, spec: []const u8) !?Http {
    const sp = std.mem.indexOfScalar(u8, spec, ' ') orelse return null;
    const method = spec[0..sp];
    const path = std.mem.trim(u8, spec[sp + 1 ..], " ");
    for ([_][]const u8{ "GET", "POST", "PUT", "PATCH", "DELETE" }) |m| {
        if (std.mem.eql(u8, m, method)) break;
    } else return null;
    if (path.len < 2 or path[0] != '/') return null;
    var params: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, path[1..], '/');
    while (it.next()) |seg| {
        if (seg.len == 0) return null;
        if (seg[0] != '{') continue;
        if (seg.len < 3 or seg[seg.len - 1] != '}') return null;
        const name = seg[1 .. seg.len - 1];
        for (name) |ch| if (!(std.ascii.isLower(ch) or std.ascii.isDigit(ch) or ch == '_')) return null;
        try params.append(arena, name);
    }
    return .{ .method = method, .path = path, .params = params.items };
}

/// The op file: declaration, handler, a plan-mode test and a test that replays the
/// fixture (plus, with `http`, the binding and a test that calls the route). It
/// compiles and passes as generated; the TODOs are the author's to fill.
pub fn opSource(arena: std.mem.Allocator, name: []const u8, file_stem: []const u8, http: ?Http) ![]u8 {
    var fields: std.ArrayList(u8) = .empty;
    var values: std.ArrayList(u8) = .empty;
    var url: []const u8 = "";
    var binding: []const u8 = "";
    var rest_test: []const u8 = "";
    var reads = false;
    if (http) |h| {
        reads = h.reads();
        for (h.params, 0..) |p, i| {
            try fields.print(arena, "{s}{s}: []const u8", .{ if (i > 0) ", " else " ", p });
            try values.print(arena, "{s}.{s} = \"x\"", .{ if (i > 0) ", " else " ", p });
        }
        if (h.params.len > 0) {
            try fields.append(arena, ' ');
            try values.append(arena, ' ');
        }
        var path_x = try arena.dupe(u8, h.path);
        for (h.params) |p| path_x = try std.mem.replaceOwned(u8, arena, path_x, try std.fmt.allocPrint(arena, "{{{s}}}", .{p}), "x");
        url = path_x;
        binding = try std.fmt.allocPrint(arena, "    .http = .{{ .method = .{s}, .path = \"{s}\" }},\n", .{ h.method, h.path });
        rest_test = try std.fmt.allocPrint(arena,
            \\
            \\test "{[name]s}: {[method]s} {[path]s}" {{
            \\    var h = try bf.testing.Harness(ops.all).init(std.testing.allocator);
            \\    defer h.deinit();
            \\    const r = try h.request(.{[method]s}, "{[url]s}", .{{{[key]s}}});
            \\    try std.testing.expectEqual(Op.http.?.status, r.status);
            \\}}
            \\
        , .{ .name = name, .method = h.method, .path = h.path, .url = url, .key = if (reads) "" else " .key = \"rest-test\" " });
    }
    const effects = if (reads) "    .effects = &.{.read},\n" else "    .effects = &.{.write},\n    .idempotency = .key_required,\n";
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
        \\{[effects]s}    .Input = struct {{{[fields]s}}},
        \\    .Output = struct {{}},
        \\    .Errors = error{{}},
        \\{[binding]s}}});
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
        \\    const r = try h.call(Op.name, Op.Input{{{[values]s}}}, .{{ .mode = .plan, .key = "plan-test" }});
        \\    try std.testing.expectEqual(@as(u16, 200), r.status);
        \\    try std.testing.expectEqual(before, try h.recordCount());
        \\}}
        \\
        \\test "{[name]s}: replay fixture" {{
        \\    var h = try bf.testing.Harness(ops.all).init(std.testing.allocator);
        \\    defer h.deinit();
        \\    try h.replay(@embedFile("../fixtures/{[stem]s}.json"));
        \\}}
        \\{[rest_test]s}
    , .{ .name = name, .stem = file_stem, .effects = effects, .fields = fields.items, .values = values.items, .binding = binding, .rest_test = rest_test });
}

/// The replay fixture: plan, commit, then the same call again, which replays. A
/// read-only op (`--http GET ...`) has nothing to commit or replay: one call.
pub fn fixtureSource(arena: std.mem.Allocator, name: []const u8, http: ?Http) ![]u8 {
    var input: std.ArrayList(u8) = .empty;
    try input.append(arena, '{');
    if (http) |h| for (h.params, 0..) |p, i| try input.print(arena, "{s}\"{s}\": \"x\"", .{ if (i > 0) ", " else " ", p });
    if (input.items.len > 1) try input.append(arena, ' ');
    try input.append(arena, '}');
    if (http) |h| if (h.reads()) return std.fmt.allocPrint(arena,
        \\{{
        \\  "calls": [
        \\    {{ "op": "{[name]s}", "input": {[input]s}, "expect": {{ "status": 200, "code": null }} }}
        \\  ]
        \\}}
        \\
    , .{ .name = name, .input = input.items });
    return std.fmt.allocPrint(arena,
        \\{{
        \\  "calls": [
        \\    {{ "op": "{[name]s}", "mode": "plan", "key": "fixture-1", "input": {[input]s}, "expect": {{ "status": 200, "code": null }} }},
        \\    {{ "op": "{[name]s}", "mode": "commit", "expect": {{ "status": 200, "code": null }} }},
        \\    {{ "op": "{[name]s}", "key": "fixture-1", "input": {[input]s}, "expect": {{ "status": 200, "code": null, "replayed": true }} }}
        \\  ]
        \\}}
        \\
    , .{ .name = name, .input = input.items });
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
    const src = try opSource(a, "invoice.void", "invoice_void", null);
    try testing.expect(std.mem.indexOf(u8, src, ".name = \"invoice.void\"") != null);
    try testing.expect(std.mem.indexOf(u8, src, "../fixtures/invoice_void.json") != null);
    const fx = try fixtureSource(a, "invoice.void", null);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, fx, .{});
    try testing.expectEqual(@as(usize, 3), v.object.get("calls").?.array.items.len);
}

test "--http scaffolds the binding, its parameters and a route test" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expect((try parseHttp(a, "FETCH /x")) == null);
    try testing.expect((try parseHttp(a, "GET things")) == null);
    try testing.expect((try parseHttp(a, "GET /things/{Id}")) == null);
    const h = (try parseHttp(a, "GET /things/{thing_id}")).?;
    const src = try opSource(a, "thing.get", "thing_get", h);
    try testing.expect(std.mem.indexOf(u8, src, ".http = .{ .method = .GET, .path = \"/things/{thing_id}\" },") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".Input = struct { thing_id: []const u8 },") != null);
    try testing.expect(std.mem.indexOf(u8, src, ".effects = &.{.read},") != null);
    try testing.expect(std.mem.indexOf(u8, src, "h.request(.GET, \"/things/x\", .{})") != null);
    const fx = try fixtureSource(a, "thing.get", h);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, a, fx, .{});
    try testing.expectEqualStrings("x", v.object.get("calls").?.array.items[0].object.get("input").?.object.get("thing_id").?.string);
    const post = try opSource(a, "thing.create", "thing_create", (try parseHttp(a, "POST /things")).?);
    try testing.expect(std.mem.indexOf(u8, post, ".idempotency = .key_required,") != null);
    try testing.expect(std.mem.indexOf(u8, post, ".key = \"rest-test\"") != null);
}
