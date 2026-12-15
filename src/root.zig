//! bifrost: an agent-native web framework for Zig 0.17.
//!
//! An application is a set of operations declared with `op(...)`. Everything an agent
//! reads (schemas, MCP tools, OpenAPI, errors with next hints) is derived from that
//! declaration at comptime. See docs/agent-contract.md.

const std = @import("std");
pub const host = @import("bifrost_host");
pub const schema = @import("schema.zig");
pub const schemaOf = schema.schemaOf;

/// Effect classes an operation may declare (contract section 1).
pub const Effect = enum { read, write, external, money, irreversible };

/// Whether a caller must send an Idempotency-Key header.
pub const Idempotency = enum { none, key_required };

/// Errors any handler may return in addition to its declared domain errors.
pub const FrameworkError = error{ OutOfMemory, StoreFailed, ExternalFailed };

/// Declare an operation. `spec` fields:
/// - `name`: dotted lowercase, e.g. `invoice.create` (rule op-name).
/// - `doc`: one or two sentences for an agent reader (rule doc-required).
/// - `effects`: subset of `Effect`; anything but `.read` needs `.idempotency = .key_required`.
/// - `Input`, `Output`: JSON-shaped types; `Errors`: the domain error set.
/// - `next` (optional): per error name, `.{ .op = "x.y", .why = "..." }` or a tuple of
///   them: operations that help the caller fix that error. Every op named must be served
///   alongside this one (rule next-unknown-op).
/// - `paths` (optional): per error name, the JSON Pointer of the input field it is
///   about, e.g. `.CustomerNotFound = "/customer_id"` (rule path-unknown-field).
pub fn op(comptime spec: anytype) type {
    const S = @TypeOf(spec);
    const effects: []const Effect = spec.effects;
    const idempotency: Idempotency = if (@hasField(S, "idempotency")) spec.idempotency else .none;

    comptime {
        validateName(spec.name);
        if (spec.doc.len == 0) @compileError("bifrost: op \"" ++ spec.name ++ "\" needs a doc (rule doc-required)");
        for (effects) |e| {
            if (e != .read and idempotency != .key_required) {
                @compileError("bifrost: op \"" ++ spec.name ++ "\" declares effect ." ++ @tagName(e) ++
                    " but idempotency = .none (rule idempotency-required)");
            }
        }
        if (@hasField(S, "next")) checkPerError(spec.name, spec.Errors, @TypeOf(spec.next), "next", "next-unknown-error");
        if (@hasField(S, "paths")) {
            checkPerError(spec.name, spec.Errors, @TypeOf(spec.paths), "paths", "path-unknown-field");
            for (@typeInfo(@TypeOf(spec.paths)).@"struct".field_names) |e| {
                const ptr: []const u8 = @field(spec.paths, e);
                if (!pointerResolves(spec.Input, ptr))
                    @compileError("bifrost: op \"" ++ spec.name ++ "\" maps error " ++ e ++ " to path \"" ++ ptr ++
                        "\", which is not a field of Input (rule path-unknown-field)");
            }
        }
    }

    return struct {
        pub const name: []const u8 = spec.name;
        pub const doc: []const u8 = spec.doc;
        pub const declared_effects = effects;
        pub const idempotency_mode = idempotency;
        pub const Input = spec.Input;
        pub const Output = spec.Output;
        pub const Errors = spec.Errors;
        pub const Result = (Errors || FrameworkError)!Output;
        pub const input_schema = schemaOf(Input);
        pub const output_schema = schemaOf(Output);
        pub const next = if (@hasField(S, "next")) spec.next else .{};

        /// The `next` hints declared for domain error `err` (by name).
        pub fn hints(comptime err: []const u8) []const host.Next {
            comptime {
                if (!@hasField(@TypeOf(next), err)) return &.{};
                const h = @field(next, err);
                const list = if (@hasField(@TypeOf(h), "op")) .{h} else h;
                var out: [list.len]host.Next = undefined;
                for (list, 0..) |item, i| {
                    validateName(item.op);
                    out[i] = .{ .op = item.op, .why = item.why };
                }
                const final = out;
                return &final;
            }
        }

        /// The input JSON Pointer declared for domain error `err`, if any.
        pub fn errorPath(comptime err: []const u8) ?[]const u8 {
            if (comptime !@hasField(S, "paths")) return null;
            if (comptime !@hasField(@TypeOf(spec.paths), err)) return null;
            return @field(spec.paths, err);
        }

        pub fn allows(comptime e: Effect) bool {
            for (declared_effects) |d| if (d == e) return true;
            return false;
        }
    };
}

fn checkPerError(comptime op_name: []const u8, comptime E: type, comptime M: type, comptime what: []const u8, comptime rule: []const u8) void {
    const declared = @typeInfo(E).error_set.error_names orelse &.{};
    for (@typeInfo(M).@"struct".field_names) |key| {
        for (declared) |d| {
            if (std.mem.eql(u8, d, key)) break;
        } else @compileError("bifrost: op \"" ++ op_name ++ "\" lists ." ++ key ++ " in ." ++ what ++
            " but Errors has no error." ++ key ++ " (rule " ++ rule ++ ")");
    }
}

/// Whether JSON Pointer `ptr` names a member reachable in `T` (array indices: any number).
fn pointerResolves(comptime T: type, comptime ptr: []const u8) bool {
    comptime {
        if (ptr.len == 0) return true;
        if (ptr[0] != '/') return false;
        const rest = ptr[1..];
        const end = std.mem.indexOfScalar(u8, rest, '/') orelse rest.len;
        const token = rest[0..end];
        const tail = rest[end..];
        return switch (@typeInfo(T)) {
            .optional => |o| pointerResolves(o.child, ptr),
            .pointer => |p| p.child != u8 and token.len > 0 and
                for (token) |c| (if (!std.ascii.isDigit(c)) break false) else true and pointerResolves(p.child, tail),
            .@"struct" => |st| for (st.field_names, st.field_types) |n, ft| {
                if (std.mem.eql(u8, n, token)) break pointerResolves(ft, tail);
            } else false,
            else => false,
        };
    }
}

fn validateName(comptime n: []const u8) void {
    if (std.mem.indexOfScalar(u8, n, '.') == null)
        @compileError("bifrost: op name \"" ++ n ++ "\" must be dotted, e.g. invoice.create (rule op-name)");
    for (n) |c| {
        if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '.' or c == '_'))
            @compileError("bifrost: op name \"" ++ n ++ "\" must be lowercase [a-z0-9_.] (rule op-name)");
    }
}

/// Mode a request runs in. In `.plan`, writes and external calls are recorded, not applied.
pub const Mode = host.Mode;

/// Per-request context handed to every handler. The only door to I/O.
pub const Ctx = struct {
    arena: std.mem.Allocator,
    mode: Mode,
    store: *host.Store,
    recorded: std.ArrayList(host.Effect),

    /// Read one record by id. Reads are recorded so commit can detect `plan_stale`.
    pub fn read(ctx: *Ctx, comptime T: type, id: []const u8) FrameworkError!?T {
        _ = ctx;
        _ = id;
        // TODO(M3): load from host.Store, record (table, id, version) for staleness checks.
        return null;
    }

    /// Insert or update a record. In plan mode only records the effect.
    pub fn write(ctx: *Ctx, comptime kind: host.EffectKind, value: anytype) FrameworkError![]const u8 {
        // TODO(M3): derive the id from the idempotency key; apply when mode == .live.
        try ctx.recorded.append(ctx.arena, .{ .kind = kind, .target = @typeName(@TypeOf(value)), .summary = "" });
        return "TODO";
    }
};

/// Serve the given operations over HTTP until the process stops. `ops` is a tuple of
/// `.{ OpType, handlerFn }` pairs; each becomes `POST /op/{OpType.name}`.
pub fn serve(io: std.Io, gpa: std.mem.Allocator, comptime ops: anytype, options: host.ServeOptions) !void {
    const table = comptime routes(ops);
    var store: host.Store = .{};
    const app: host.App = .{ .io = io, .routes = &table, .store = &store };
    return host.Transport.serve(io, gpa, &app, options);
}

/// The comptime routing table for `ops` (same tuple as `serve`). Exposed so tests can
/// drive an app through `host.App.handle` without a socket.
pub fn routes(comptime ops: anytype) [ops.len]host.Route {
    comptime {
        var table: [ops.len]host.Route = undefined;
        for (ops, 0..) |pair, i| {
            const O = pair[0];
            checkHandler(O, @TypeOf(pair[1]));
            for (table[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, O.name))
                    @compileError("bifrost: op \"" ++ O.name ++ "\" is served twice (rule op-unique)");
            }
            table[i] = .{
                .name = O.name,
                .call = Adapter(O, pair[1]).call,
                .idempotency_key_required = O.idempotency_mode == .key_required,
            };
        }
        for (ops) |pair| {
            const O = pair[0];
            for (@typeInfo(@TypeOf(O.next)).@"struct".field_names) |err| {
                for (O.hints(err)) |h| {
                    for (ops) |other| {
                        if (std.mem.eql(u8, other[0].name, h.op)) break;
                    } else @compileError("bifrost: op \"" ++ O.name ++ "\" points error." ++ err ++ " to \"" ++
                        h.op ++ "\", which is not served (rule next-unknown-op)");
                }
            }
        }
        const final = table;
        return final;
    }
}

/// Turns a host call into a typed handler call: decode, run, encode, map errors.
fn Adapter(comptime O: type, comptime handler: anytype) type {
    return struct {
        fn call(c: *const host.Call) host.Outcome {
            const input = switch (decode(O.Input, c.arena, c.body)) {
                .ok => |v| v,
                .err => |p| return .{ .err = p },
            };
            var ctx: Ctx = .{ .arena = c.arena, .mode = c.mode, .store = c.store, .recorded = .empty };
            const output = handler(&ctx, input) catch |err| return .{ .err = problemFor(O, err) };
            const data = std.json.Stringify.valueAlloc(c.arena, output, .{}) catch
                return .{ .err = internal("Out of memory encoding the output", true) };
            return .{ .ok = .{ .data = data, .effects = ctx.recorded.items } };
        }
    };
}

fn Decoded(comptime T: type) type {
    return union(enum) { ok: T, err: host.Problem };
}

/// Decode `body` as `T`: JSON syntax first, then `schema.check` for a JSON Pointer to
/// the first bad member, then the typed parse.
fn decode(comptime T: type, arena: std.mem.Allocator, body: []const u8) Decoded(T) {
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| return .{ .err = switch (err) {
        error.OutOfMemory => internal("Out of memory decoding the input", true),
        error.DuplicateField => badInput("", "a member appears twice"),
        else => badInput("", "the body is not valid JSON; send a JSON object matching the op's input schema"),
    } };
    const found = schema.check(T, arena, &value) catch return .{ .err = internal("Out of memory decoding the input", true) };
    if (found) |v| return .{ .err = badInput(v.path, v.detail) };
    const typed = std.json.parseFromValueLeaky(T, arena, value, .{ .ignore_unknown_fields = false }) catch |err| return .{ .err = switch (err) {
        error.OutOfMemory => internal("Out of memory decoding the input", true),
        else => badInput("", @errorName(err)),
    } };
    return .{ .ok = typed };
}

fn badInput(path: []const u8, detail: []const u8) host.Problem {
    var p = host.Problem.framework(400, "invalid_input", "Input does not match the operation's input schema");
    p.path = path;
    p.detail = detail;
    return p;
}

fn internal(title: []const u8, retryable: bool) host.Problem {
    var p = host.Problem.framework(500, "internal", title);
    p.retryable = retryable;
    return p;
}

/// Map a handler error to its problem: declared domain errors are 422 with the
/// declaration's `next` hints and `paths`; framework errors are 500.
fn problemFor(comptime O: type, err: (O.Errors || FrameworkError)) host.Problem {
    if (comptime (@typeInfo(O.Errors).error_set.error_names orelse &.{}).len == 0) return switch (err) {
        error.OutOfMemory => internal("Out of memory", true),
        error.StoreFailed => internal("Store failed", true),
        error.ExternalFailed => internal("External call failed", true),
    };
    return switch (err) {
        error.OutOfMemory => internal("Out of memory", true),
        error.StoreFailed => internal("Store failed", true),
        error.ExternalFailed => internal("External call failed", true),
        inline else => |e| comptime blk: {
            const name = @errorName(e);
            const code = host.errorCode(name);
            break :blk .{
                .status = 422,
                .code = code,
                .type = "urn:op:" ++ O.name ++ ":" ++ code,
                .title = host.errorTitle(name),
                .path = O.errorPath(name),
                .next = O.hints(name),
            };
        },
    };
}

fn checkHandler(comptime O: type, comptime H: type) void {
    const shape = "bifrost: handler for \"" ++ O.name ++ "\" must be fn(*bifrost.Ctx, " ++
        "@\"" ++ O.name ++ "\".Input) Result (rule handler-shape)";
    const info = switch (@typeInfo(H)) {
        .@"fn" => |f| f,
        else => @compileError(shape),
    };
    if (info.param_types.len != 2 or info.param_types[0] != *Ctx or info.param_types[1] != O.Input or
        info.return_type != O.Result) @compileError(shape);
}

test {
    std.testing.refAllDecls(@This());
    _ = schema;
}

test "op rejects writes without idempotency" {
    // Uncomment to see the compile error agents should get:
    // _ = op(.{ .name = "x.y", .doc = "d", .effects = &.{.write}, .Input = struct {}, .Output = struct {}, .Errors = error{} });
}

const test_app = struct {
    const Greet = op(.{
        .name = "greet.say",
        .doc = "Say hello.",
        .effects = &.{.read},
        .Input = struct { name: []const u8, times: u8 = 1 },
        .Output = struct { text: []const u8, mode: Mode },
        .Errors = error{NameTooLong},
        .next = .{ .NameTooLong = .{ .op = "greet.shorten", .why = "get a name that fits" } },
        .paths = .{ .NameTooLong = "/name" },
    });

    const Shorten = op(.{
        .name = "greet.shorten",
        .doc = "Shorten a name to at most 8 bytes.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct { name: []const u8 },
        .Output = struct { name: []const u8 },
        .Errors = error{},
    });

    fn shorten(_: *Ctx, in: Shorten.Input) Shorten.Result {
        return .{ .name = in.name[0..@min(in.name.len, 8)] };
    }

    fn greet(ctx: *Ctx, in: Greet.Input) Greet.Result {
        if (in.name.len > 8) return error.NameTooLong;
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "hello {s} x{d}", .{ in.name, in.times }), .mode = ctx.mode };
    }

    const table = routes(.{ .{ Greet, greet }, .{ Shorten, shorten } });

    fn call(arena: std.mem.Allocator, path: []const u8, query: []const u8, body: []const u8) !struct { u16, std.json.ObjectMap } {
        return callKeyed(arena, path, query, body, null);
    }

    fn callKeyed(arena: std.mem.Allocator, path: []const u8, query: []const u8, body: []const u8, key: ?[]const u8) !struct { u16, std.json.ObjectMap } {
        var store: host.Store = .{};
        const app: host.App = .{ .io = std.testing.io, .routes = &table, .store = &store };
        const res = app.handle(arena, .{ .method = .POST, .path = path, .query = query, .body = body, .idempotency_key = key });
        const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{});
        return .{ res.status, v.object };
    }
};

test "serve: decoded input, typed output, envelope" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const status, const env = try test_app.call(arena_state.allocator(), "/op/greet.say", "mode=plan", "{\"name\":\"ana\",\"times\":2}");
    try std.testing.expectEqual(@as(u16, 200), status);
    try std.testing.expect(env.get("ok").?.bool);
    const data = env.get("data").?.object;
    try std.testing.expectEqualStrings("hello ana x2", data.get("text").?.string);
    try std.testing.expectEqualStrings("plan", data.get("mode").?.string);
}

test "serve: unknown input fields are rejected" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const status, const env = try test_app.call(arena_state.allocator(), "/op/greet.say", "", "{\"name\":\"ana\",\"nmae\":\"x\"}");
    try std.testing.expectEqual(@as(u16, 400), status);
    const e = env.get("error").?.object;
    try std.testing.expectEqualStrings("invalid_input", e.get("code").?.string);
    try std.testing.expectEqualStrings("/nmae", e.get("path").?.string);
}

test "serve: invalid_input path points at the first bad member" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const cases = [_][2][]const u8{
        .{ "{}", "/name" },
        .{ "{\"name\":\"a\",\"times\":300}", "/times" },
        .{ "{\"name\":1}", "/name" },
        .{ "[1]", "" },
        .{ "{\"name\":", "" },
    };
    for (cases) |c| {
        _, const env = try test_app.call(arena, "/op/greet.say", "", c[0]);
        try std.testing.expectEqualStrings(c[1], env.get("error").?.object.get("path").?.string);
    }
}

test "serve: missing field and bad JSON are invalid_input" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    for ([_][]const u8{ "{}", "", "{\"name\":", "{\"name\":\"a\",\"times\":300}" }) |body| {
        const status, const env = try test_app.call(arena, "/op/greet.say", "", body);
        try std.testing.expectEqual(@as(u16, 400), status);
        try std.testing.expectEqualStrings("invalid_input", env.get("error").?.object.get("code").?.string);
    }
}

test "serve: domain errors carry code and type" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const status, const env = try test_app.call(arena_state.allocator(), "/op/greet.say", "", "{\"name\":\"bartholomew\"}");
    try std.testing.expectEqual(@as(u16, 422), status);
    const e = env.get("error").?.object;
    try std.testing.expectEqualStrings("name_too_long", e.get("code").?.string);
    try std.testing.expectEqualStrings("urn:op:greet.say:name_too_long", e.get("type").?.string);
    try std.testing.expectEqualStrings("Name too long", e.get("title").?.string);
    try std.testing.expectEqualStrings("/name", e.get("path").?.string);
    try std.testing.expect(!e.get("retryable").?.bool);
    const hint = e.get("next").?.array.items[0].object;
    try std.testing.expectEqualStrings("greet.shorten", hint.get("op").?.string);
    try std.testing.expectEqualStrings("get a name that fits", hint.get("why").?.string);
}

test "serve: write ops need an Idempotency-Key; ops without domain errors work" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const body = "{\"name\":\"bartholomew\"}";
    const s1, _ = try test_app.call(arena, "/op/greet.shorten", "", body);
    try std.testing.expectEqual(@as(u16, 428), s1);
    const s2, const env = try test_app.callKeyed(arena, "/op/greet.shorten", "", body, "k1");
    try std.testing.expectEqual(@as(u16, 200), s2);
    try std.testing.expectEqualStrings("bartholo", env.get("data").?.object.get("name").?.string);
}

test "op declaration rules are compile errors" {
    // Each line below fails to compile with the named rule. Uncomment one to see it.
    // rule next-unknown-error:
    // _ = op(.{ .name = "x.y", .doc = "d", .effects = &.{.read}, .Input = struct {}, .Output = struct {}, .Errors = error{A}, .next = .{ .B = .{ .op = "x.z", .why = "w" } } });
    // rule path-unknown-field:
    // _ = op(.{ .name = "x.y", .doc = "d", .effects = &.{.read}, .Input = struct { a: u8 }, .Output = struct {}, .Errors = error{A}, .paths = .{ .A = "/b" } });
    // rule next-unknown-op: serve an op whose `next` names an op that is not served.
    try std.testing.expect(comptime pointerResolves(struct { a: []const struct { b: ?u8 } }, "/a/0/b"));
    try std.testing.expect(!comptime pointerResolves(struct { a: []const struct { b: u8 } }, "/a/x/b"));
    try std.testing.expect(!comptime pointerResolves(struct { a: u8 }, "/b"));
}
