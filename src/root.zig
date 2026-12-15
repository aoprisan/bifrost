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

/// Declare an operation. `spec` fields: name, doc, effects, idempotency (optional),
/// Input, Output, Errors, next (optional: per error, the op names that help fix it).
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

        pub fn allows(comptime e: Effect) bool {
            for (declared_effects) |d| if (d == e) return true;
            return false;
        }
    };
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
            table[i] = .{ .name = O.name, .call = Adapter(O, pair[1]).call };
        }
        const final = table;
        return final;
    }
}

/// Turns a host call into a typed handler call: decode, run, encode, map errors.
fn Adapter(comptime O: type, comptime handler: anytype) type {
    return struct {
        fn call(c: *const host.Call) host.Outcome {
            const input = std.json.parseFromSliceLeaky(O.Input, c.arena, c.body, .{
                .allocate = .alloc_always,
                .ignore_unknown_fields = false,
            }) catch |err| return .{ .err = invalidInput(err) };

            var ctx: Ctx = .{ .arena = c.arena, .mode = c.mode, .store = c.store, .recorded = .empty };
            const output = handler(&ctx, input) catch |err| return .{ .err = problemFor(O, err) };
            const data = std.json.Stringify.valueAlloc(c.arena, output, .{}) catch
                return .{ .err = internal("Out of memory encoding the output", true) };
            return .{ .ok = .{ .data = data, .effects = ctx.recorded.items } };
        }
    };
}

// TODO(M2): JSON Pointer `path` of the first bad field.
fn invalidInput(err: anyerror) host.Problem {
    var p = host.Problem.framework(400, "invalid_input", "Input does not match the operation's input schema");
    p.detail = switch (err) {
        error.UnknownField => "unknown field; the input schema is closed (additionalProperties: false)",
        error.MissingField => "a required field is missing",
        error.DuplicateField => "a field appears twice",
        error.InvalidEnumTag => "a value is not one of the allowed enum strings",
        error.Overflow, error.InvalidNumber, error.InvalidCharacter => "a number is out of range or malformed",
        error.UnexpectedToken => "a value has the wrong JSON type",
        error.UnexpectedEndOfInput => "the body is empty or truncated; send a JSON object",
        error.SyntaxError => "the body is not valid JSON",
        error.OutOfMemory => return internal("Out of memory decoding the input", true),
        else => @errorName(err),
    };
    return p;
}

fn internal(title: []const u8, retryable: bool) host.Problem {
    var p = host.Problem.framework(500, "internal", title);
    p.retryable = retryable;
    return p;
}

// TODO(M2): `next` hints from the declaration; framework codes from contract section 4.
fn problemFor(comptime O: type, err: (O.Errors || FrameworkError)) host.Problem {
    return switch (err) {
        error.OutOfMemory => internal("Out of memory", true),
        error.StoreFailed => internal("Store failed", true),
        error.ExternalFailed => internal("External call failed", true),
        inline else => |e| comptime blk: {
            const code = host.errorCode(@errorName(e));
            break :blk .{
                .status = 422,
                .code = code,
                .type = "urn:op:" ++ O.name ++ ":" ++ code,
                .title = host.errorTitle(@errorName(e)),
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
    });

    fn greet(ctx: *Ctx, in: Greet.Input) Greet.Result {
        if (in.name.len > 8) return error.NameTooLong;
        return .{ .text = try std.fmt.allocPrint(ctx.arena, "hello {s} x{d}", .{ in.name, in.times }), .mode = ctx.mode };
    }

    const table = routes(.{.{ Greet, greet }});

    fn call(arena: std.mem.Allocator, path: []const u8, query: []const u8, body: []const u8) !struct { u16, std.json.ObjectMap } {
        var store: host.Store = .{};
        const app: host.App = .{ .io = std.testing.io, .routes = &table, .store = &store };
        const res = app.handle(arena, .{ .method = .POST, .path = path, .query = query, .body = body });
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
    try std.testing.expectEqualStrings("invalid_input", env.get("error").?.object.get("code").?.string);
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
}
