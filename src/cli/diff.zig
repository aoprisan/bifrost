//! `bifrost contract diff <old> <new>`: compare two `{"ops":[...]}` documents (the
//! output of `<app> contract`) and classify each change.
//!
//! Breaking: an op removed; input gains a required field, loses a field, a field
//! becomes required, accepts fewer enum values or stops accepting null; output loses
//! a field, a field stops being required, gains enum values or may now be null; any
//! type change; new effect kinds; idempotency `none` → `key_required`; an op that
//! becomes a job or stops being one (callers get 202 `job_started` instead of the
//! result, or the reverse); an op that becomes priced or costs more units (callers'
//! budgets run out sooner, answering 429 `budget_exceeded`). A lower or dropped cost
//! is reported as not breaking.
//! A breaking change to an op is acknowledged when the new descriptor's `breaking`
//! text is set and differs from the old one. Removals have no declaration left to
//! carry that text, so they are acknowledged with `--allow-removal`.

const std = @import("std");
const Value = std.json.Value;

/// One JSON line of output.
pub const Change = struct {
    op: []const u8,
    /// JSON Pointer into the descriptor, e.g. `/input/properties/currency`.
    path: []const u8,
    change: []const u8,
    breaking: bool,
    acknowledged: bool,
};

pub const Options = struct { allow_removal: bool = false };

const Ctx = struct {
    arena: std.mem.Allocator,
    out: *std.ArrayList(Change),
    op: []const u8,
    ack: bool,

    fn add(c: Ctx, path: []const u8, change: []const u8, breaking: bool) !void {
        try c.out.append(c.arena, .{ .op = c.op, .path = path, .change = change, .breaking = breaking, .acknowledged = breaking and c.ack });
    }
};

/// Every difference between `old_doc` and `new_doc`, in op order.
pub fn diff(arena: std.mem.Allocator, old_doc: []const u8, new_doc: []const u8, opts: Options) ![]Change {
    const old_v = try std.json.parseFromSliceLeaky(Value, arena, old_doc, .{});
    const new_v = try std.json.parseFromSliceLeaky(Value, arena, new_doc, .{});
    const old_ops = old_v.object.get("ops").?.array.items;
    const new_ops = new_v.object.get("ops").?.array.items;
    var out: std.ArrayList(Change) = .empty;

    for (old_ops) |o| {
        const name = o.object.get("name").?.string;
        const n = find(new_ops, name) orelse {
            try out.append(arena, .{ .op = name, .path = "", .change = "op_removed", .breaking = true, .acknowledged = opts.allow_removal });
            continue;
        };
        const c: Ctx = .{ .arena = arena, .out = &out, .op = name, .ack = acknowledged(o, n) };
        try compareOp(c, o.object, n.object);
    }
    for (new_ops) |n| {
        const name = n.object.get("name").?.string;
        if (find(old_ops, name) == null)
            try out.append(arena, .{ .op = name, .path = "", .change = "op_added", .breaking = false, .acknowledged = false });
    }
    return out.items;
}

fn find(ops: []const Value, name: []const u8) ?Value {
    for (ops) |o| if (std.mem.eql(u8, o.object.get("name").?.string, name)) return o;
    return null;
}

fn acknowledged(old: Value, new: Value) bool {
    const nb = new.object.get("breaking") orelse return false;
    if (nb != .string) return false;
    const ob = old.object.get("breaking") orelse return true;
    return ob != .string or !std.mem.eql(u8, ob.string, nb.string);
}

fn compareOp(c: Ctx, o: std.json.ObjectMap, n: std.json.ObjectMap) !void {
    // Effects: a new kind is breaking (a caller's approval policy may not cover it).
    const oe = o.get("effects").?.array.items;
    const ne = n.get("effects").?.array.items;
    for (ne) |e| if (!containsString(oe, e.string))
        try c.add(try ptr(c.arena, "/effects", e.string), "effect_added", true);
    for (oe) |e| if (!containsString(ne, e.string))
        try c.add(try ptr(c.arena, "/effects", e.string), "effect_removed", false);

    const oi = o.get("idempotency").?.string;
    const ni = n.get("idempotency").?.string;
    if (!std.mem.eql(u8, oi, ni))
        try c.add("/idempotency", if (std.mem.eql(u8, ni, "key_required")) "idempotency_key_now_required" else "idempotency_relaxed", std.mem.eql(u8, ni, "key_required"));

    const oj = if (o.get("job")) |v| v == .bool and v.bool else false;
    const nj = if (n.get("job")) |v| v == .bool and v.bool else false;
    if (oj != nj) try c.add("/job", if (nj) "now_a_job" else "no_longer_a_job", true);

    // Auth: absent means none. Requiring a credential breaks callers that send none.
    const oa: []const u8 = if (o.get("auth")) |v| (if (v == .string) v.string else "none") else "none";
    const na: []const u8 = if (n.get("auth")) |v| (if (v == .string) v.string else "none") else "none";
    if (!std.mem.eql(u8, oa, na)) try c.add("/auth", if (std.mem.eql(u8, na, "required")) "auth_now_required" else "auth_relaxed", std.mem.eql(u8, na, "required"));

    // Cost: absent means free. More units per call spend a caller's budget sooner.
    const oc = costOf(o);
    const nc = costOf(n);
    if (nc > oc) try c.add("/cost", if (oc == 0) "cost_added" else "cost_raised", true);
    if (nc < oc) try c.add("/cost", if (nc == 0) "cost_removed" else "cost_lowered", false);

    // A REST route (`route`): adding one is safe; moving, removing or changing its
    // statuses breaks the clients that use it.
    const or_ = o.get("route");
    const nr = n.get("route");
    if (or_ != null and nr == null) try c.add("/route", "route_removed", true);
    if (or_ == null and nr != null) try c.add("/route", "route_added", false);
    if (or_ != null and nr != null and !try sameJson(c.arena, or_.?, nr.?)) try c.add("/route", "route_changed", true);

    const oerr = o.get("errors").?.array.items;
    const nerr = n.get("errors").?.array.items;
    for (nerr) |e| if (find2(oerr, e) == null)
        try c.add(try ptr(c.arena, "/errors", codeOf(e)), "error_added", false);
    for (oerr) |e| if (find2(nerr, e) == null)
        try c.add(try ptr(c.arena, "/errors", codeOf(e)), "error_removed", false);

    try compareSchema(c, "/input_schema", schemaOf(o, "input"), schemaOf(n, "input"), .input);
    try compareSchema(c, "/output_schema", schemaOf(o, "output"), schemaOf(n, "output"), .output);
}

/// The `input_schema`/`output_schema` member, or `input`/`output` in snapshots made
/// before bifrost 0.2.
fn schemaOf(m: std.json.ObjectMap, comptime which: []const u8) Value {
    return m.get(which ++ "_schema") orelse m.get(which).?;
}

/// The descriptor's `cost` in units per call; 0 when absent (a free op).
fn costOf(m: std.json.ObjectMap) i64 {
    const v = m.get("cost") orelse return 0;
    return switch (v) {
        .integer => |i| i,
        else => 0,
    };
}

fn codeOf(e: Value) []const u8 {
    return switch (e) {
        .string => |s| s,
        .object => |m| if (m.get("code")) |v| v.string else "",
        else => "",
    };
}

fn find2(list: []const Value, e: Value) ?Value {
    for (list) |x| if (std.mem.eql(u8, codeOf(x), codeOf(e))) return x;
    return null;
}

fn containsString(list: []const Value, s: []const u8) bool {
    for (list) |x| if (x == .string and std.mem.eql(u8, x.string, s)) return true;
    return false;
}

/// `base` + "/" + `token`, with JSON Pointer escaping.
fn ptr(arena: std.mem.Allocator, base: []const u8, token: []const u8) ![]const u8 {
    const t1 = try std.mem.replaceOwned(u8, arena, token, "~", "~0");
    const t2 = try std.mem.replaceOwned(u8, arena, t1, "/", "~1");
    return std.mem.concat(arena, u8, &.{ base, "/", t2 });
}

const Dir = enum { input, output };

const Shape = struct { schema: std.json.ObjectMap, nullable: bool };

/// `{"anyOf":[T,{"type":"null"}]}` is T, nullable.
fn shape(v: Value) Shape {
    const m = v.object;
    if (m.get("anyOf")) |any| {
        var inner: ?std.json.ObjectMap = null;
        var nullable = false;
        for (any.array.items) |alt| {
            if (alt.object.get("type")) |t| if (t == .string and std.mem.eql(u8, t.string, "null")) {
                nullable = true;
                continue;
            };
            inner = alt.object;
        }
        if (nullable and any.array.items.len == 2) if (inner) |i| return .{ .schema = i, .nullable = true };
    }
    return .{ .schema = m, .nullable = false };
}

fn typeOf(m: std.json.ObjectMap) []const u8 {
    if (m.get("type")) |t| if (t == .string) return t.string;
    if (m.get("anyOf") != null) return "anyOf";
    return "any";
}

fn compareSchema(c: Ctx, path: []const u8, old: Value, new: Value, dir: Dir) anyerror!void {
    const os = shape(old);
    const ns = shape(new);
    if (os.nullable != ns.nullable) {
        // Input: no longer accepting null breaks callers. Output: newly null breaks readers.
        const now_nullable = ns.nullable;
        try c.add(path, if (now_nullable) "now_nullable" else "no_longer_nullable", (dir == .input) != now_nullable);
    }
    const ot = typeOf(os.schema);
    const nt = typeOf(ns.schema);
    if (!std.mem.eql(u8, ot, nt)) return c.add(path, "type_changed", true);
    if (std.mem.eql(u8, ot, "anyOf")) {
        if (!try sameJson(c.arena, old, new)) try c.add(path, "type_changed", true);
        return;
    }

    if (os.schema.get("enum")) |oenum| if (ns.schema.get("enum")) |nenum| {
        for (oenum.array.items) |e| if (!containsString(nenum.array.items, e.string))
            try c.add(try ptr(c.arena, path, e.string), "enum_value_removed", dir == .input);
        for (nenum.array.items) |e| if (!containsString(oenum.array.items, e.string))
            try c.add(try ptr(c.arena, path, e.string), "enum_value_added", dir == .output);
    };

    try compareBounds(c, path, os.schema, ns.schema, dir);

    if (std.mem.eql(u8, ot, "array")) {
        if (os.schema.get("items")) |oi| if (ns.schema.get("items")) |ni|
            try compareSchema(c, try std.mem.concat(c.arena, u8, &.{ path, "/items" }), oi, ni, dir);
        return;
    }
    if (!std.mem.eql(u8, ot, "object")) return;

    const empty: std.json.ObjectMap = .empty;
    const oprops = if (os.schema.get("properties")) |p| p.object else empty;
    const nprops = if (ns.schema.get("properties")) |p| p.object else empty;
    const oreq = if (os.schema.get("required")) |r| r.array.items else &[_]Value{};
    const nreq = if (ns.schema.get("required")) |r| r.array.items else &[_]Value{};
    const base = try std.mem.concat(c.arena, u8, &.{ path, "/properties" });

    var it = oprops.iterator();
    while (it.next()) |kv| {
        const p = try ptr(c.arena, base, kv.key_ptr.*);
        const nv = nprops.get(kv.key_ptr.*) orelse {
            // Input rejects unknown members, so callers still sending it break.
            try c.add(p, "field_removed", true);
            continue;
        };
        const was = containsString(oreq, kv.key_ptr.*);
        const is = containsString(nreq, kv.key_ptr.*);
        if (!was and is) try c.add(p, "now_required", dir == .input);
        if (was and !is) try c.add(p, "no_longer_required", dir == .output);
        try compareSchema(c, p, kv.value_ptr.*, nv, dir);
    }
    var it2 = nprops.iterator();
    while (it2.next()) |kv| {
        if (oprops.get(kv.key_ptr.*) != null) continue;
        const required = containsString(nreq, kv.key_ptr.*);
        try c.add(try ptr(c.arena, base, kv.key_ptr.*), if (required) "required_field_added" else "field_added", dir == .input and required);
    }
}

/// JSON Schema bounds: a lower bound (`min*`) rising, or an upper bound (`max*`) falling
/// or appearing, narrows what is allowed ("bound_tightened"); the reverse widens it
/// ("bound_loosened"). Narrower input breaks callers; wider output breaks readers.
fn compareBounds(c: Ctx, path: []const u8, o: std.json.ObjectMap, n: std.json.ObjectMap, dir: Dir) !void {
    const lower = [_][]const u8{ "minLength", "minimum", "minItems" };
    const upper = [_][]const u8{ "maxLength", "maximum", "maxItems" };
    inline for (.{ lower, upper }, 0..) |keys, kind| {
        for (keys) |k| {
            const ov = number(o.get(k));
            const nv = number(n.get(k));
            if (ov == null and nv == null) continue;
            const tightened: ?bool = if (ov) |a| (if (nv) |b|
                (if (a == b) null else if (kind == 0) b > a else b < a)
            else
                false) else true;
            const t = tightened orelse continue;
            const p = try std.mem.concat(c.arena, u8, &.{ path, "/", k });
            try c.add(p, if (t) "bound_tightened" else "bound_loosened", if (dir == .input) t else !t);
        }
    }
}

fn number(v: ?Value) ?f64 {
    return switch (v orelse return null) {
        .integer => |i| @floatFromInt(i),
        .float => |f| f,
        else => null,
    };
}

fn sameJson(arena: std.mem.Allocator, a: Value, b: Value) !bool {
    const sa = try std.json.Stringify.valueAlloc(arena, a, .{});
    const sb = try std.json.Stringify.valueAlloc(arena, b, .{});
    return std.mem.eql(u8, sa, sb);
}

const testing = std.testing;

fn op(comptime extra: []const u8, comptime input: []const u8, comptime output: []const u8) []const u8 {
    return "{\"name\":\"x.do\",\"doc\":\"d\"," ++ extra ++ "\"input\":" ++ input ++ ",\"output\":" ++ output ++ ",\"http\":{},\"mcp\":{}}";
}

const obj_in =
    \\{"type":"object","properties":{"a":{"type":"string"},"cur":{"type":"string","enum":["EUR","USD"]},"note":{"anyOf":[{"type":"string"},{"type":"null"}]}},"required":["a"],"additionalProperties":false}
;
const obj_out =
    \\{"type":"object","properties":{"id":{"type":"string"},"tags":{"type":"array","items":{"type":"string"}}},"required":["id","tags"],"additionalProperties":false}
;
const base_meta = "\"effects\":[\"read\"],\"idempotency\":\"none\",\"errors\":[],";

fn doc(comptime ops: []const u8) []const u8 {
    return "{\"ops\":[" ++ ops ++ "]}";
}

fn has(changes: []const Change, path: []const u8, change: []const u8, breaking: bool) bool {
    for (changes) |ch| {
        if (std.mem.eql(u8, ch.path, path) and std.mem.eql(u8, ch.change, change) and ch.breaking == breaking) return true;
    }
    return false;
}

test "tighter input bounds and looser output bounds are breaking" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const old_in =
        \\{"type":"object","properties":{"q":{"type":"string","minLength":1,"maxLength":200},"n":{"type":"integer","maximum":50}},"required":["q"],"additionalProperties":false}
    ;
    const new_in =
        \\{"type":"object","properties":{"q":{"type":"string","minLength":2,"maxLength":300},"n":{"type":"integer","maximum":50,"minimum":1}},"required":["q"],"additionalProperties":false}
    ;
    const old_out =
        \\{"type":"object","properties":{"items":{"type":"array","maxItems":10,"items":{"type":"string"}}},"required":["items"],"additionalProperties":false}
    ;
    const new_out =
        \\{"type":"object","properties":{"items":{"type":"array","items":{"type":"string"}}},"required":["items"],"additionalProperties":false}
    ;
    const ch = try diff(a.allocator(), doc(op(base_meta, old_in, old_out)), doc(op(base_meta, new_in, new_out)), .{});
    try testing.expect(has(ch, "/input_schema/properties/q/minLength", "bound_tightened", true));
    try testing.expect(has(ch, "/input_schema/properties/q/maxLength", "bound_loosened", false));
    try testing.expect(has(ch, "/input_schema/properties/n/minimum", "bound_tightened", true));
    try testing.expect(has(ch, "/output_schema/properties/items/maxItems", "bound_loosened", true));
    try testing.expectEqual(@as(usize, 4), ch.len);
}

test "identical contracts have no changes" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const d = doc(op(base_meta, obj_in, obj_out));
    try testing.expectEqual(@as(usize, 0), (try diff(a.allocator(), d, d, .{})).len);
}

test "input changes" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const new_in =
        \\{"type":"object","properties":{"a":{"type":"integer"},"cur":{"type":"string","enum":["EUR","RON"]},"note":{"type":"string"},"b":{"type":"string"},"c":{"type":"string"}},"required":["a","c"],"additionalProperties":false}
    ;
    const ch = try diff(a.allocator(), doc(op(base_meta, obj_in, obj_out)), doc(op(base_meta, new_in, obj_out)), .{});
    try testing.expect(has(ch, "/input_schema/properties/a", "type_changed", true));
    try testing.expect(has(ch, "/input_schema/properties/cur/USD", "enum_value_removed", true));
    try testing.expect(has(ch, "/input_schema/properties/cur/RON", "enum_value_added", false));
    try testing.expect(has(ch, "/input_schema/properties/note", "no_longer_nullable", true));
    try testing.expect(has(ch, "/input_schema/properties/b", "field_added", false));
    try testing.expect(has(ch, "/input_schema/properties/c", "required_field_added", true));
    for (ch) |x| try testing.expect(!x.acknowledged);
}

test "output changes, effects, idempotency, ops added and removed" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const new_out =
        \\{"type":"object","properties":{"tags":{"anyOf":[{"type":"array","items":{"type":"string"}},{"type":"null"}]},"extra":{"type":"string"}},"required":[],"additionalProperties":false}
    ;
    const new_meta = "\"effects\":[\"read\",\"write\"],\"idempotency\":\"key_required\",\"errors\":[{\"code\":\"gone\"}],";
    const old = doc(op(base_meta, obj_in, obj_out) ++ ",{\"name\":\"y.old\"," ++ base_meta ++ "\"input\":{},\"output\":{}}");
    const new = doc(op(new_meta, obj_in, new_out) ++ ",{\"name\":\"z.new\"," ++ base_meta ++ "\"input\":{},\"output\":{}}");
    const ch = try diff(a.allocator(), old, new, .{});
    try testing.expect(has(ch, "/output_schema/properties/id", "field_removed", true));
    try testing.expect(has(ch, "/output_schema/properties/tags", "no_longer_required", true));
    try testing.expect(has(ch, "/output_schema/properties/tags", "now_nullable", true));
    try testing.expect(has(ch, "/output_schema/properties/extra", "field_added", false));
    try testing.expect(has(ch, "/effects/write", "effect_added", true));
    try testing.expect(has(ch, "/idempotency", "idempotency_key_now_required", true));
    try testing.expect(has(ch, "/errors/gone", "error_added", false));
    try testing.expect(has(ch, "", "op_removed", true));
    try testing.expect(has(ch, "", "op_added", false));

    const allowed = try diff(a.allocator(), old, new, .{ .allow_removal = true });
    for (allowed) |x| if (std.mem.eql(u8, x.change, "op_removed")) try testing.expect(x.acknowledged);
}

test "an op becoming a job is breaking" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const old = doc(op(base_meta, obj_in, obj_out));
    const new = doc(op(base_meta ++ "\"job\":true,", obj_in, obj_out));
    try testing.expect(has(try diff(a.allocator(), old, new, .{}), "/job", "now_a_job", true));
    try testing.expect(has(try diff(a.allocator(), new, old, .{}), "/job", "no_longer_a_job", true));
}

test "a priced op or a higher cost is breaking; a lower cost is not" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const free = doc(op(base_meta, obj_in, obj_out));
    const two = doc(op(base_meta ++ "\"cost\":2,", obj_in, obj_out));
    const five = doc(op(base_meta ++ "\"cost\":5,", obj_in, obj_out));
    try testing.expect(has(try diff(a.allocator(), free, two, .{}), "/cost", "cost_added", true));
    try testing.expect(has(try diff(a.allocator(), two, five, .{}), "/cost", "cost_raised", true));
    try testing.expect(has(try diff(a.allocator(), five, two, .{}), "/cost", "cost_lowered", false));
    try testing.expect(has(try diff(a.allocator(), two, free, .{}), "/cost", "cost_removed", false));
    try testing.expectEqual(@as(usize, 0), (try diff(a.allocator(), two, two, .{})).len);
}

test "breaking text acknowledges an op's breaking changes once" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const old_in =
        \\{"type":"object","properties":{"a":{"type":"string"}},"required":["a"],"additionalProperties":false}
    ;
    const new_in =
        \\{"type":"object","properties":{"a":{"type":"integer"}},"required":["a"],"additionalProperties":false}
    ;
    const marked = base_meta ++ "\"breaking\":\"a is now a number\",";
    const ch = try diff(a.allocator(), doc(op(base_meta, old_in, obj_out)), doc(op(marked, new_in, obj_out)), .{});
    try testing.expectEqual(@as(usize, 1), ch.len);
    try testing.expect(ch[0].acknowledged);
    // The same text again does not cover a new breaking change.
    const again = try diff(a.allocator(), doc(op(marked, new_in, obj_out)), doc(op(marked, old_in, obj_out)), .{});
    try testing.expect(!again[0].acknowledged);
}

test "a new REST route is safe; a changed or removed one is breaking" {
    var a: std.heap.ArenaAllocator = .init(testing.allocator);
    defer a.deinit();
    const plain = doc(op(base_meta, obj_in, obj_out));
    const get = doc(op(base_meta ++ "\"route\":{\"method\":\"GET\",\"path\":\"/x/{a}\",\"status\":200,\"errors\":{}},", obj_in, obj_out));
    const moved = doc(op(base_meta ++ "\"route\":{\"method\":\"GET\",\"path\":\"/y/{a}\",\"status\":200,\"errors\":{}},", obj_in, obj_out));
    try testing.expect(has(try diff(a.allocator(), plain, get, .{}), "/route", "route_added", false));
    try testing.expect(has(try diff(a.allocator(), get, plain, .{}), "/route", "route_removed", true));
    try testing.expect(has(try diff(a.allocator(), get, moved, .{}), "/route", "route_changed", true));
    try testing.expectEqual(@as(usize, 0), (try diff(a.allocator(), get, get, .{})).len);
}
