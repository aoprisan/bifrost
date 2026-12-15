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
pub const Mode = enum { live, plan };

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

/// Serve the given operations. `ops` is a tuple of `.{ OpType, handlerFn }` pairs.
pub fn serve(io: std.Io, gpa: std.mem.Allocator, comptime ops: anytype, options: host.ServeOptions) !void {
    inline for (ops) |pair| {
        const O = pair[0];
        const handler = pair[1];
        comptime checkHandler(O, @TypeOf(handler));
    }
    // TODO(M1): build the routing table at comptime and hand it to host.serve.
    return host.serve(io, gpa, options);
}

fn checkHandler(comptime O: type, comptime H: type) void {
    const info = @typeInfo(H).@"fn";
    if (info.param_types.len != 2)
        @compileError("bifrost: handler for \"" ++ O.name ++ "\" must be fn(*Ctx, Input) Result (rule handler-shape)");
}

test {
    std.testing.refAllDecls(@This());
    _ = schema;
}

test "op rejects writes without idempotency" {
    // Uncomment to see the compile error agents should get:
    // _ = op(.{ .name = "x.y", .doc = "d", .effects = &.{.write}, .Input = struct {}, .Output = struct {}, .Errors = error{} });
}
