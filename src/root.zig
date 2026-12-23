//! bifrost: an agent-native web framework for Zig 0.17.
//!
//! An application is a set of operations declared with `op(...)`. Everything an agent
//! reads (schemas, MCP tools, OpenAPI, errors with next hints) is derived from that
//! declaration at comptime. See docs/agent-contract.md.

const std = @import("std");
pub const host = @import("bifrost_host");
pub const schema = @import("schema.zig");
pub const schemaOf = schema.schemaOf;
/// Discovery documents generated from op declarations (descriptors, OpenAPI, MCP, ...).
pub const contract = @import("contract.zig");
/// Test helpers: run ops through the real pipeline on an in-memory store.
pub const testing = @import("testing.zig");
const untrusted_mod = @import("untrusted.zig");
/// Text from outside the app, sent as `{"untrusted": …}` with `x-untrusted` in the
/// schema (contract section 8). Use it for output and record fields holding what users
/// or third parties wrote; read it as `.value`. Not allowed in `Input`.
pub const Untrusted = untrusted_mod.Untrusted;
const json_mod = @import("json.zig");
/// Any JSON value, kept as it is (schema `{}`); see `json.zig`.
pub const Json = json_mod.Json;
/// A member that is absent, null or a value (`home: bf.Maybe(Home) = .absent`).
pub const Maybe = json_mod.Maybe;
/// Who may call an op (`.auth` in `op`): `none`, `optional` or `required`.
pub const Auth = host.Auth;
/// Wrap text from outside the app: `.name = bf.untrusted(in.name)`.
pub const untrusted = untrusted_mod.untrusted;

/// Effect classes an operation may declare (contract section 1).
pub const Effect = enum { read, write, external, money, irreversible };

/// Whether a caller must send an Idempotency-Key header.
pub const Idempotency = enum { none, key_required };

/// Errors any handler may return in addition to its declared domain errors.
/// `EffectNotDeclared`: the handler wrote without declaring `.write` (a bug; 500).
pub const FrameworkError = error{ OutOfMemory, StoreFailed, ExternalFailed, EffectNotDeclared, InvalidCursor };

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
/// - `cost` (optional): abstract cost units per call, published in descriptors. Each
///   call reports `cost: {units, remaining}` in its envelope and, under
///   `ServeOptions.cost_budget`, spends them from the caller's budget (429
///   `budget_exceeded` once it is used up).
/// - `job` (optional, default false): the op runs in the background (contract 2.1). A
///   live call (or a commit) with valid input answers 202 `job_started` with a `job`
///   URL, `/_agent/jobs/{id}`; the job's `response` there is the envelope a synchronous
///   call would have returned. Plan mode still answers at once. For long-running work.
/// - `breaking` (optional): why this release changes the op incompatibly. Published in
///   the descriptor; `bifrost contract diff` accepts breaking changes to an op only when
///   its new `breaking` text is set and differs from the old one.
/// - `http` (optional): a plain HTTP route into the op for clients that are not agents
///   (REST binding, docs/rest-bindings.md), besides `POST /op/{name}`:
///   `.{ .method = .GET, .path = "/invoices/{invoice_id}" }`. More members:
///   `.status` (200, 201, 202 or 204; default 200, or 204 for an empty `Output`),
///   `.location` (a `Location` template filled from `Output`, e.g. with 201),
///   `.idempotency = .optional` (a keyed op runs without an Idempotency-Key, once per
///   call; not for money/irreversible ops) and `.errors` (per error name, the status
///   instead of 422, e.g. `.{ .InvoiceNotFound = 404 }`). The input is assembled from
///   the `{field}` path parameters, the query and the JSON body; the answer is the
///   output itself, or `application/problem+json`. Rules `http-*` (see
///   `host.rest.check`) are compile errors. `.body = .{ .value = "doc" }` puts the
///   whole JSON body into input member `doc` (a `bf.Json`, say); `.body = .{ .raw =
///   "photo" }` puts the raw bytes, base64, into string member `photo`; `.max_body`
///   (bytes) raises or lowers `ServeOptions.max_body` for this route (413).
/// - `auth` (optional, default `.none`): `.required` answers 401 `unauthorized` to a
///   call without a valid bearer credential (`ctx.issueCredential`); `.optional` lets
///   it through. Either way `ctx.caller()` is the credential's subject, and
///   Idempotency-Keys are kept per caller.
/// - `context` (optional): `.{ .request = true }` gives `ctx.request()` the peer and
///   client address and `ServeOptions.context_headers`; `.presence = true` adds
///   `online` (live-channel connections) and `active_day`.
/// - `live` (optional, default false): a live-channel command, run for a client frame
///   `{"op": "<command>", ...}` (`live.Options.commands`) or on connect
///   (`live.Options.on_connect`), never at `/op`, over MCP or REST, and in no discovery
///   document. Read-only (rule live-op-read-only); it sees the connection:
///   `ctx.subscribe`, `ctx.unsubscribe`, `ctx.topics`, `ctx.reply`.
/// - `every_ms` (optional): the server calls the op itself, with input `{}`, once in each
///   interval of this many milliseconds (at least 100), for work that is due at a time:
///   ending auctions, sending reminders. Find what is due with an indexed `ctx.query` and
///   `ctx.now()`; a limit per call keeps others from waiting. An interval's changes are
///   made once even when the server dies, a call that changes nothing leaves no trace,
///   and intervals missed while the server was down are not made up for. Clients cannot
///   call the op and no document lists it (rules schedule-input, schedule-internal).
/// - `trace` (optional): which of its calls keep a trace (`host.TraceMode`), instead of
///   `ServeOptions.trace`.
pub fn op(comptime spec: anytype) type {
    const S = @TypeOf(spec);
    const effects: []const Effect = spec.effects;
    const idempotency: Idempotency = if (@hasField(S, "idempotency")) spec.idempotency else .none;
    // Evaluated here, not lazily in the returned type, so an `http-*` rule error has a
    // note at the author's `bf.op(...)` (where `bifrost check` reports it).
    const binding: ?host.rest.Binding = if (@hasField(S, "http")) bindingOf(spec.name, spec.http, spec.Input, spec.Output, spec.Errors, effects) else null;

    comptime {
        validateName(spec.name);
        if (spec.doc.len == 0) @compileError("bifrost: op \"" ++ spec.name ++ "\" needs a doc (rule doc-required)");
        if (untrusted_mod.untrustedPath(spec.Input)) |p|
            @compileError("bifrost: op \"" ++ spec.name ++ "\" takes an Untrusted value in its input at " ++ p ++
                "; Untrusted marks output text (rule untrusted-in-input)");
        if (@typeInfo(spec.Output) == .@"struct" and @hasField(spec.Output, "next_cursor") and
            @FieldType(spec.Output, "next_cursor") != ?[]const u8)
            @compileError("bifrost: op \"" ++ spec.name ++ "\" has Output.next_cursor of type " ++
                @typeName(@FieldType(spec.Output, "next_cursor")) ++ "; a page cursor is ?[]const u8 (rule cursor-type)");
        for (effects) |e| {
            if (e != .read and idempotency != .key_required) {
                @compileError("bifrost: op \"" ++ spec.name ++ "\" declares effect ." ++ @tagName(e) ++
                    " but idempotency = .none (rule idempotency-required)");
            }
        }
        if (@hasField(S, "live") and spec.live) {
            for (effects) |e| if (e != .read)
                @compileError("bifrost: op \"" ++ spec.name ++ "\" is a live-channel command (.live = true) but declares effect ." ++
                    @tagName(e) ++ "; commands only read (rule live-op-read-only)");
            if (@hasField(S, "http"))
                @compileError("bifrost: op \"" ++ spec.name ++ "\" is a live-channel command (.live = true) and also binds a REST route; a command is reached only on the live channel (rule live-op-read-only)");
        }
        if (@hasField(S, "every_ms")) {
            const where = "bifrost: op \"" ++ spec.name ++ "\" is called by the server (.every_ms)";
            if (spec.every_ms < 100)
                @compileError(where ++ " more often than every 100 ms (rule schedule-input)");
            if (@typeInfo(spec.Input) != .@"struct") @compileError(where ++ " with input {}, so Input must be a struct (rule schedule-input)");
            const in = @typeInfo(spec.Input).@"struct";
            for (in.field_names, in.field_types, in.field_attrs) |n, t, at| if (at.default_value_ptr == null and @typeInfo(t) != .optional)
                @compileError(where ++ " with input {}, but Input." ++ n ++ " has no default (rule schedule-input)");
            for (.{ "http", "live", "job", "auth" }) |f| if (@hasField(S, f))
                @compileError(where ++ " and no client can call it, but it sets ." ++ f ++ " (rule schedule-internal)");
            for (effects) |e| if (e == .money or e == .irreversible)
                @compileError(where ++ " but declares effect ." ++ @tagName(e) ++ ", which a human approves first; queue the work and let someone call an op for it (rule schedule-internal)");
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
        /// An `Output` field `next_cursor: ?[]const u8` is a page cursor: it goes in the
        /// envelope as `next_cursor`, not in `data`, and not in the output schema.
        pub const has_cursor = @hasField(Output, "next_cursor");
        pub const output_schema = if (has_cursor) schema.objectSchemaSkipping(Output, &.{}, "next_cursor") else schemaOf(Output);
        pub const next = if (@hasField(S, "next")) spec.next else .{};
        pub const cost: ?u32 = if (@hasField(S, "cost")) spec.cost else null;
        pub const job: bool = if (@hasField(S, "job")) spec.job else false;
        pub const breaking: ?[]const u8 = if (@hasField(S, "breaking")) spec.breaking else null;
        /// The op's REST binding (`spec.http`), or null.
        pub const http: ?host.rest.Binding = binding;
        /// Who may call it (`spec.auth`).
        pub const auth: host.Auth = if (@hasField(S, "auth")) spec.auth else .none;
        /// A live-channel command (`spec.live`).
        pub const live: bool = if (@hasField(S, "live")) spec.live else false;
        /// How often the server calls it (`spec.every_ms`), or null.
        pub const every_ms: ?u32 = if (@hasField(S, "every_ms")) spec.every_ms else null;
        /// No client can call it: a live-channel command or a scheduled op.
        pub const internal: bool = live or every_ms != null;
        /// Which calls keep a trace (`spec.trace`); null: the server's setting.
        pub const trace: ?host.TraceMode = if (@hasField(S, "trace")) spec.trace else null;
        /// What the op learns about the request (`spec.context`).
        pub const context: host.Context = if (@hasField(S, "context")) .{
            .request = if (@hasField(@TypeOf(spec.context), "request")) spec.context.request else false,
            .presence = if (@hasField(@TypeOf(spec.context), "presence")) spec.context.presence else false,
        } else .{};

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

/// The `host.rest.Binding` for `op_name`'s `.http` declaration, checked by
/// `host.rest.check` (a broken rule is a compile error).
fn bindingOf(comptime op_name: []const u8, comptime h: anytype, comptime Input: type, comptime Output: type, comptime Errors: type, comptime effects: []const Effect) host.rest.Binding {
    comptime {
        const H = @TypeOf(h);
        const where = "bifrost: op \"" ++ op_name ++ "\" binds " ++ @tagName(@as(host.rest.Method, h.method)) ++ " " ++ h.path;
        if (@typeInfo(Input) != .@"struct") @compileError(where ++ ": a bound op's Input must be a struct (rule http-param-type)");
        const in = @typeInfo(Input).@"struct";
        var fields: []const host.rest.Field = &.{};
        for (in.field_names, in.field_types) |n, t| fields = fields ++ &[_]host.rest.Field{.{ .name = n, .kind = kindOf(t) }};
        var errors: []const host.rest.ErrorStatus = &.{};
        if (@hasField(H, "errors")) for (@typeInfo(@TypeOf(h.errors)).@"struct".field_names) |n| {
            if (!hasError(Errors, n))
                @compileError(where ++ ": .errors names " ++ n ++ ", which is not in Errors (rule http-error-unknown)");
            errors = errors ++ &[_]host.rest.ErrorStatus{.{ .code = host.errorCode(n), .status = @field(h.errors, n) }};
        };
        const empty_output = Output == void or (@typeInfo(Output) == .@"struct" and @typeInfo(Output).@"struct".field_names.len == 0);
        const b: host.rest.Binding = .{
            .method = h.method,
            .path = h.path,
            .status = if (@hasField(H, "status")) h.status else if (empty_output) 204 else 200,
            .location = if (@hasField(H, "location")) h.location else null,
            .key = if (@hasField(H, "idempotency")) h.idempotency else .required,
            .errors = errors,
            .fields = fields,
            .body = if (@hasField(H, "body")) bodyOf(h.body) else .members,
            .max_body = if (@hasField(H, "max_body")) h.max_body else null,
        };
        var codes: []const []const u8 = &.{};
        for (@typeInfo(Errors).error_set.error_names orelse &.{}) |n| codes = codes ++ &[_][]const u8{host.errorCode(n)};
        var outs: ?[]const []const u8 = null;
        if (@typeInfo(Output) == .@"struct") {
            var names: []const []const u8 = &.{};
            for (@typeInfo(Output).@"struct".field_names) |n| names = names ++ &[_][]const u8{n};
            outs = names;
        }
        var read_only = true;
        var gated = false;
        for (effects) |e| {
            if (e != .read) read_only = false;
            if (e == .money or e == .irreversible) gated = true;
        }
        if (host.rest.check(b, .{ .read_only = read_only, .gated = gated, .error_codes = codes, .output_fields = outs })) |v|
            @compileError(where ++ ": " ++ v.message ++ (if (v.subject.len > 0) " (" ++ v.subject ++ ")" else "") ++ " (rule " ++ v.rule ++ ")");
        const final = b;
        return final;
    }
}

/// `.body = .{ .value = "doc" }` or `.{ .raw = "photo" }` as a `host.rest.Body`.
fn bodyOf(comptime b: anytype) host.rest.Body {
    const B = @TypeOf(b);
    if (B == host.rest.Body) return b;
    if (@hasField(B, "value")) return .{ .value = b.value };
    if (@hasField(B, "raw")) return .{ .raw = b.raw };
    @compileError("bifrost: .http.body is .{ .value = \"member\" } or .{ .raw = \"member\" }");
}

fn hasError(comptime E: type, comptime name: []const u8) bool {
    for (@typeInfo(E).error_set.error_names orelse &.{}) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// How a path or query string converts to an input member of type `T`.
fn kindOf(comptime T: type) host.rest.Kind {
    return switch (@typeInfo(T)) {
        .optional => |o| kindOf(o.child),
        .int, .comptime_int => .integer,
        .float, .comptime_float => .number,
        .bool => .boolean,
        .@"enum" => .string,
        .pointer => |p| if (p.size == .slice and p.child == u8) .string else .other,
        .@"union" => if (@hasDecl(T, "MaybeChild")) kindOf(T.MaybeChild) else .other,
        else => .other,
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

/// Declare an outside service (payments, email, a third-party API) that handlers call
/// with `ctx.external`. `spec` fields:
/// - `name`: dotted lowercase, e.g. `payments.charge` (rule op-name).
/// - `doc`: what the service does, for an agent reader.
/// - `Request`, `Response`: JSON-shaped types.
/// - `planned`: `fn (Request) Response`, what plan mode pretends the service answered
///   (plan mode never calls out), e.g. a placeholder charge id.
/// The implementation, which does the I/O, is given to `serve` with `bf.externals`.
pub fn external(comptime spec: anytype) type {
    comptime validateName(spec.name);
    if (spec.doc.len == 0) @compileError("bifrost: external \"" ++ spec.name ++ "\" needs a doc (rule doc-required)");
    return struct {
        pub const name: []const u8 = spec.name;
        pub const doc: []const u8 = spec.doc;
        pub const Request = spec.Request;
        pub const Response = spec.Response;
        pub const planned: fn (Request) Response = spec.planned;
    };
}

/// The implementations of the app's outside services, for `ServeOptions.externals`:
/// a tuple of `.{ E, impl }` pairs, `E` from `bf.external` and `impl` a
/// `fn (io: std.Io, arena: std.mem.Allocator, key: []const u8, request: E.Request) anyerror!E.Response`.
/// `key` is the same whenever the call is retried: send it as the service's idempotency
/// key. Implementations do I/O, so they live outside `ops/` (rule handler-io).
pub fn externals(comptime impls: anytype) host.Externals {
    comptime {
        for (impls, 0..) |pair, i| for (0..i) |j| {
            if (std.mem.eql(u8, impls[j][0].name, pair[0].name))
                @compileError("bifrost: external \"" ++ pair[0].name ++ "\" is implemented twice (rule external-unique)");
        };
    }
    const S = struct {
        fn call(_: ?*const anyopaque, req: host.ExternalRequest) anyerror![]const u8 {
            inline for (impls) |pair| {
                const E = pair[0];
                if (std.mem.eql(u8, req.service, E.name)) {
                    const typed = try std.json.parseFromSliceLeaky(E.Request, req.arena, req.request, .{ .allocate = .alloc_always });
                    const out = try pair[1](req.io, req.arena, req.key, typed);
                    return std.json.Stringify.valueAlloc(req.arena, out, .{});
                }
            }
            std.log.scoped(.bifrost).warn("no implementation for external service \"{s}\"; add it to ServeOptions.externals", .{req.service});
            return error.UnknownService;
        }
    };
    return .{ .call = S.call };
}

/// Mode a request runs in. In `.plan`, writes and external calls are recorded, not applied.
pub const Mode = host.Mode;

/// Per-request context handed to every handler. The only door to I/O.
///
/// Records are stored per table as JSON. A type's table is its `table` decl if it has
/// one, else the snake_case of its name (`Invoice` -> `invoice`); new ids are
/// `{prefix}_{16 hex}` with `prefix` from an `id_prefix` decl or the table's first three
/// letters. A type with an `id: []const u8` field gets the new id written into it.
///
/// In `.plan` mode writes are recorded, not applied, and later reads see them; ids are
/// derived from the Idempotency-Key, so a plan and its commit report the same ids.
pub const Ctx = struct {
    arena: std.mem.Allocator,
    mode: Mode,
    tx: *host.Tx,
    declared: []const Effect,
    /// The call's clock (Unix nanoseconds); see `now`.
    now_ns: i64 = 0,
    /// See `caller`.
    subject: ?[]const u8 = null,
    /// See `request`.
    info: RequestInfo = .{},
    /// Set by `fail`: the detail of the domain error the handler returns.
    detail: ?[]const u8 = null,

    /// Where a call came from, for ops declared with `.context` (zero otherwise).
    pub const RequestInfo = struct {
        /// The connection's address.
        peer: ?[]const u8 = null,
        /// The client's address: the last `X-Forwarded-For` hop when the peer is a
        /// trusted proxy (`ServeOptions.trusted_proxies`), else the peer.
        client_ip: ?[]const u8 = null,
        /// The connection came from a trusted proxy (`ServeOptions.trusted_proxies`):
        /// believe headers a proxy sets (a country header) only when this is true.
        proxied: bool = false,
        /// The request headers named in `ServeOptions.context_headers`.
        headers: ?std.json.ObjectMap = null,
        /// Open live-channel connections (`.context = .{ .presence = true }`).
        online: u64 = 0,
        /// Callers whose credential was used in the last 24 hours (presence).
        active_day: u64 = 0,

        /// Header `name` (lowercase), if `ServeOptions.context_headers` keeps it.
        pub fn header(r: RequestInfo, name: []const u8) ?[]const u8 {
            const h = r.headers orelse return null;
            const v = h.get(name) orelse return null;
            return if (v == .string) v.string else null;
        }
    };

    /// The call's time, Unix nanoseconds: recorded, and the same on replay. Handlers
    /// use this, never the system clock.
    pub fn now(ctx: *const Ctx) i64 {
        return ctx.now_ns;
    }

    /// The authenticated caller (the subject its bearer credential was issued for),
    /// for ops declared with `.auth`. Never null under `.auth = .required`.
    pub fn caller(ctx: *const Ctx) ?[]const u8 {
        return ctx.subject;
    }

    /// Where the call came from (`.context = .{ .request = true }`, presence with
    /// `.presence = true`).
    pub fn request(ctx: *const Ctx) RequestInfo {
        return ctx.info;
    }

    /// Return domain error `err` with a `detail` for the caller:
    /// `return ctx.fail(error.Full, "three swaps are open; take one down first")`.
    pub fn fail(ctx: *Ctx, err: anytype, detail: []const u8) @TypeOf(err) {
        ctx.detail = detail;
        return err;
    }

    /// Mint a bearer credential for `subject` and return it: a caller sends it as
    /// `Authorization: Bearer <token>` (or `?token=` on the live channel) and ops with
    /// `.auth` see `subject` as `caller()`. Needs `.write`. Stored hashed; listed as a
    /// `call credential.issue` effect; traces show `<credential>`, never the token.
    /// In plan mode the token is the string `"planned"`.
    pub fn issueCredential(ctx: *Ctx, subject: []const u8) FrameworkError![]const u8 {
        try ctx.need(.write);
        return ctx.tx.issueCredential(subject);
    }

    /// A random code of `len` characters from `alphabet` (at most 64 characters, each
    /// drawn from a secure random byte): `ctx.randomCode(8, "ABCDEFGHJKLMNPQRSTUVWXYZ23456789")`.
    /// For values a caller must not guess; replay draws the same. Needs `.write`.
    pub fn randomCode(ctx: *Ctx, comptime len: usize, comptime alphabet: []const u8) FrameworkError![]const u8 {
        comptime if (len == 0 or len > 64 or alphabet.len < 2 or alphabet.len > 256) @compileError("bifrost: randomCode takes 1 to 64 characters from 2 to 256 symbols");
        try ctx.need(.write);
        const hex = try ctx.tx.randomBytes(len);
        const out = try ctx.arena.alloc(u8, len);
        for (out, 0..) |*c, i| {
            const b = std.fmt.parseInt(u8, hex[2 * i .. 2 * i + 2], 16) catch 0;
            c.* = alphabet[b % alphabet.len];
        }
        return out;
    }

    /// Revoke every credential issued for `subject`, and close its live connections (1008)
    /// once the call commits, also when the call issues a new one. Needs `.write`.
    pub fn revokeCredentials(ctx: *Ctx, subject: []const u8) FrameworkError!void {
        try ctx.need(.write);
        return ctx.tx.revokeCredentials(subject);
    }

    /// Send `message` (any JSON-encodable value) on the live channel once the call
    /// commits: to the connections of subject `to`, or to every connection when `to`
    /// is null. Nothing is sent in plan mode or on replay. Needs `.write`.
    pub fn notify(ctx: *Ctx, to: ?[]const u8, message: anytype) FrameworkError!void {
        try ctx.need(.write);
        return ctx.tx.notify(to, try std.json.Stringify.valueAlloc(ctx.arena, message, .{}));
    }

    /// Send `message` (any JSON-encodable value) on the live channel once the call
    /// commits, to every connection subscribed to `topic` (all when null); `key` is
    /// what throttling merges on (`live.Options.throttle_ms`), e.g. a ticker. Nothing
    /// is sent in plan mode or on replay. Needs `.write`.
    pub fn publish(ctx: *Ctx, topic: ?[]const u8, key: ?[]const u8, message: anytype) FrameworkError!void {
        try ctx.need(.write);
        return ctx.tx.publish(topic, key, try std.json.Stringify.valueAlloc(ctx.arena, message, .{}));
    }

    /// Live-channel commands (`.live = true`): subscribe this connection to `topic`,
    /// so `publish(topic, ...)` and `Feed.publish(topic, ...)` reach it.
    pub fn subscribe(ctx: *Ctx, topic: []const u8) FrameworkError!void {
        return ctx.tx.subscribe(topic);
    }

    /// Live-channel commands: unsubscribe this connection from `topic`; whether it was
    /// subscribed.
    pub fn unsubscribe(ctx: *Ctx, topic: []const u8) bool {
        return ctx.tx.unsubscribe(topic);
    }

    /// Live-channel commands: this connection's topics, in the order subscribed.
    pub fn topics(ctx: *Ctx) FrameworkError![]const []const u8 {
        return ctx.tx.topics();
    }

    /// Live-channel commands: send `message` (any JSON-encodable value) to this
    /// connection alone, now, before anything published later (a snapshot).
    pub fn reply(ctx: *Ctx, message: anytype) FrameworkError!void {
        ctx.tx.reply(try std.json.Stringify.valueAlloc(ctx.arena, message, .{}));
    }

    /// When `subject` was last seen, Unix nanoseconds, to the second: its last request with a
    /// credential, or the credential's issue; null when never. Read like a record
    /// (host table `_seen`), so it replays.
    pub fn lastSeen(ctx: *Ctx, subject: []const u8) FrameworkError!?i64 {
        const body = (try ctx.tx.get(host.Store.seen_table, subject)) orelse return null;
        const v = std.json.parseFromSliceLeaky(struct { seen_ns: i64 }, ctx.arena, body, .{ .ignore_unknown_fields = true }) catch return null;
        return v.seen_ns;
    }

    /// Records of `T` whose top-level member `field` equals `value` (any JSON value),
    /// at most `limit`, ordered by id. Read like `list`, so not re-checked at commit.
    /// Fast when `T` declares an index that starts with `field` (see `query`).
    pub fn find(ctx: *Ctx, comptime T: type, comptime field: []const u8, value: anytype, limit: usize) FrameworkError![]T {
        comptime if (!@hasField(T, field)) @compileError("bifrost: find on " ++ @typeName(T) ++ " by \"" ++ field ++ "\", which is not a field of it");
        const bodies = try ctx.tx.find(tableIn(ctx.tx.store, T), field, try std.json.Stringify.valueAlloc(ctx.arena, value, .{}), limit);
        const out = try ctx.arena.alloc(T, bodies.len);
        for (bodies, out) |b, *o| o.* = try decodeRecord(T, ctx.arena, b);
        return out;
    }

    /// One page of the records of `T` that match, in order:
    ///
    /// ```
    /// const page = try ctx.query(Order, .{
    ///     .where = .{ .customer = in.customer, .state = .open, .total = .{ .gte = 100 } },
    ///     .order_by = .created_ns,
    ///     .desc = true,
    ///     .after = in.cursor,
    ///     .limit = in.limit,
    /// });
    /// return .{ .items = page.items, .next_cursor = page.next };
    /// ```
    ///
    /// - `where` (optional): every member must equal its value (null matches a null or
    ///   absent member), or lie in a range (`gt`, `gte`, `lt`, `lte`), or be a
    ///   `bf.given(optional)`, which filters only when there is a value.
    /// - `order_by` (optional): a member, then id; by id without it. Null members come
    ///   first, or last with `.desc = true`.
    /// - `after` (optional): `Page.next` of the page before. One that does not fit
    ///   answers 400 `invalid_input` at `/cursor`.
    /// - `limit`: records in a page.
    ///
    /// Without an index the whole table is read. Declare the ones an app's queries need
    /// on the record type: the members compared for equality, then the one ordered by:
    /// `pub const indexes = .{ .{ .customer, .state, .created_ns }, .{.email} };`. The
    /// server builds them the first time the type is used, and drops those no longer
    /// declared. Read like `list`: not re-checked at commit.
    pub fn query(ctx: *Ctx, comptime T: type, options: anytype) FrameworkError!Page(T) {
        const O = @TypeOf(options);
        comptime {
            for (std.meta.fieldNames(O)) |n| {
                const known = for ([_][]const u8{ "where", "order_by", "desc", "after", "limit" }) |k| {
                    if (std.mem.eql(u8, n, k)) break true;
                } else false;
                if (!known) @compileError("bifrost: ctx.query has no option \"" ++ n ++ "\"; it takes where, order_by, desc, after and limit (rule query-option)");
            }
            if (!@hasField(O, "limit")) @compileError("bifrost: ctx.query needs a limit (rule query-option)");
        }
        var where: std.ArrayList(host.queries.Where) = .empty;
        if (@hasField(O, "where")) inline for (comptime std.meta.fieldNames(@TypeOf(options.where))) |f| {
            comptime checkMember(T, f, "a query by");
            const F = @FieldType(T, f);
            const v = @field(options.where, f);
            const V = @TypeOf(v);
            if (comptime @typeInfo(V) != .@"struct") {
                try where.append(ctx.arena, .{ .field = f, .value = try jsonOf(F, ctx.arena, v) });
            } else if (comptime @hasField(V, "given")) {
                if (v.given) |x| try where.append(ctx.arena, .{ .field = f, .value = try jsonOf(F, ctx.arena, x) });
            } else inline for (comptime std.meta.fieldNames(V)) |cmp| {
                const compare = comptime std.meta.stringToEnum(host.queries.Compare, cmp) orelse
                    @compileError("bifrost: a range on \"" ++ f ++ "\" has \"" ++ cmp ++ "\"; use gt, gte, lt or lte (rule query-option)");
                try where.append(ctx.arena, .{ .field = f, .compare = compare, .value = try jsonOf(F, ctx.arena, @field(v, cmp)) });
            }
        };
        const order: ?[]const u8 = comptime if (!@hasField(O, "order_by")) null else blk: {
            if (@TypeOf(options.order_by) != @TypeOf(.enum_literal)) @compileError("bifrost: order_by names a field, e.g. .created_ns (rule query-option)");
            const name = @tagName(options.order_by);
            if (std.mem.eql(u8, name, "id")) break :blk null;
            checkMember(T, name, "a query ordered by");
            break :blk name;
        };
        const rows = try ctx.tx.select(tableIn(ctx.tx.store, T), .{
            .where = where.items,
            .order_by = order,
            .desc = if (@hasField(O, "desc")) options.desc else false,
            .after = if (@hasField(O, "after")) options.after else null,
            .limit = options.limit,
        });
        const items = try ctx.arena.alloc(T, rows.bodies.len);
        for (rows.bodies, items) |b, *o| o.* = try decodeRecord(T, ctx.arena, b);
        return .{ .items = items, .next = rows.next };
    }

    fn jsonOf(comptime F: type, arena: std.mem.Allocator, value: anytype) error{OutOfMemory}![]const u8 {
        const v: F = value;
        return std.json.Stringify.valueAlloc(arena, v, .{});
    }

    /// Insert `value` under an id the handler chooses (a client-chosen id, a natural
    /// key); `error.Conflict` when the id is taken. Needs `.write`.
    pub fn insertAs(ctx: *Ctx, comptime T: type, id: []const u8, value: T) (FrameworkError || error{Conflict})!void {
        try ctx.need(.write);
        var v = value;
        if (@hasField(T, "id")) v.id = id;
        try ctx.tx.insert(tableIn(ctx.tx.store, T), id, try encodeRecord(ctx.arena, v));
    }

    /// Read one record by id; null when absent. The version read is recorded so a
    /// commit of this plan fails with `plan_stale` if the record changes meanwhile.
    pub fn read(ctx: *Ctx, comptime T: type, id: []const u8) FrameworkError!?T {
        const body = (try ctx.tx.get(tableIn(ctx.tx.store, T), id)) orelse return null;
        return try decodeRecord(T, ctx.arena, body);
    }

    /// Up to `limit` records of `T`, ordered by id. Not re-checked at commit.
    pub fn list(ctx: *Ctx, comptime T: type, limit: usize) FrameworkError![]T {
        const bodies = try ctx.tx.list(tableIn(ctx.tx.store, T), limit);
        const out = try ctx.arena.alloc(T, bodies.len);
        for (bodies, out) |b, *o| o.* = try decodeRecord(T, ctx.arena, b);
        return out;
    }

    /// Up to `limit` records of `T` with ids after `after` (exclusive), ordered by id:
    /// one page of a cursor walk. Pass the last id of the previous page, or null to
    /// start; when a full page comes back, its last id is the next cursor.
    pub fn listAfter(ctx: *Ctx, comptime T: type, after: ?[]const u8, limit: usize) FrameworkError![]T {
        const bodies = try ctx.tx.listAfter(tableIn(ctx.tx.store, T), after, limit);
        const out = try ctx.arena.alloc(T, bodies.len);
        for (bodies, out) |b, *o| o.* = try decodeRecord(T, ctx.arena, b);
        return out;
    }

    /// Insert `value` as a new record and return its id. Needs `.write`.
    pub fn insert(ctx: *Ctx, comptime T: type, value: T) FrameworkError![]const u8 {
        try ctx.need(.write);
        const id = try ctx.tx.newId(comptime prefixOf(T));
        var v = value;
        if (@hasField(T, "id")) v.id = id;
        ctx.tx.insert(tableIn(ctx.tx.store, T), id, try encodeRecord(ctx.arena, v)) catch |err| return switch (err) {
            error.Conflict => error.StoreFailed,
            else => |e| e,
        };
        return id;
    }

    /// Replace record `id` with `value`. Needs `.write`.
    pub fn update(ctx: *Ctx, comptime T: type, id: []const u8, value: T) (FrameworkError || error{NotFound})!void {
        try ctx.need(.write);
        var v = value;
        if (@hasField(T, "id")) v.id = id;
        try ctx.tx.update(tableIn(ctx.tx.store, T), id, try encodeRecord(ctx.arena, v));
    }

    /// Delete record `id`. Needs `.write`.
    pub fn delete(ctx: *Ctx, comptime T: type, id: []const u8) (FrameworkError || error{NotFound})!void {
        try ctx.need(.write);
        try ctx.tx.delete(tableIn(ctx.tx.store, T), id);
    }

    /// Report how far a job op got: `done` of `total` (null when unknown) units of
    /// work, with a short `message` for the caller. Callers polling the job's URL, or
    /// following its event stream, see it at once as the job document's `progress`
    /// (contract 2.1). Outside a job run (plan mode, a test call, a replay) it does
    /// nothing, so handlers call it unconditionally. Needs no effect.
    pub fn progress(ctx: *Ctx, done: u64, total: ?u64, message: []const u8) void {
        ctx.tx.progress(.{ .done = done, .total = total, .message = message });
    }

    /// Call outside service `E` (declared with `bf.external`). Needs `.external`. In
    /// `.plan` mode nothing is called and `E.planned(request)` comes back; on trace
    /// replay, the recorded response. The call and its response are recorded in the
    /// trace and listed as an `external` effect. A failure (or a response that does not
    /// decode as `E.Response`) is `error.ExternalFailed`: 500, retryable, nothing applied.
    ///
    /// The server goes on with other calls while the service answers. For that a live
    /// handler is stopped here, its writes undone, and run again from the start once the
    /// answer is there, so a handler must depend on nothing but `ctx` and its input.
    /// Until the call ends, others wait before they write what it read or wrote, or take
    /// it to an outside service themselves; a list or query counts as its whole table.
    pub fn external(ctx: *Ctx, comptime E: type, req_value: E.Request) FrameworkError!E.Response {
        try ctx.need(.external);
        const req = try std.json.Stringify.valueAlloc(ctx.arena, req_value, .{});
        const planned = try std.json.Stringify.valueAlloc(ctx.arena, E.planned(req_value), .{});
        const res = try ctx.tx.external(E.name, req, planned);
        return std.json.parseFromSliceLeaky(E.Response, ctx.arena, res, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            error.ExternalFailed;
    }

    /// Move money through outside service `E` (declared with `bf.external`): `external`,
    /// but it needs `.money` and is listed as a `money` effect. Declare the op with
    /// `.money` so a human approves the call before it runs (contract 2.2). Plan mode
    /// moves nothing and gets `E.planned(request)`; replay gets the recorded response.
    pub fn money(ctx: *Ctx, comptime E: type, req_value: E.Request) FrameworkError!E.Response {
        try ctx.need(.money);
        const req = try std.json.Stringify.valueAlloc(ctx.arena, req_value, .{});
        const planned = try std.json.Stringify.valueAlloc(ctx.arena, E.planned(req_value), .{});
        const res = try ctx.tx.money(E.name, req, planned);
        return std.json.parseFromSliceLeaky(E.Response, ctx.arena, res, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch
            error.ExternalFailed;
    }

    fn need(ctx: *const Ctx, e: Effect) error{EffectNotDeclared}!void {
        for (ctx.declared) |d| if (d == e) return;
        return error.EffectNotDeclared;
    }
};

/// `T`'s table, kept in memory when `T` declares `pub const durability = .memory`.
fn tableIn(store: *host.Store, comptime T: type) []const u8 {
    const t = comptime tableOf(T);
    if (comptime isMemory(T)) store.markMemory(t);
    store.declareIndexes(t, comptime indexesOf(T));
    return t;
}

/// Whether record type `T` declares `pub const durability = .memory`: stored in an
/// in-memory table (same reads, never on disk, empty after a restart), for values a
/// feed rewrites all the time (quotes).
pub fn isMemory(comptime T: type) bool {
    comptime {
        if (!@hasDecl(T, "durability")) return false;
        const d: Durability = T.durability;
        return d == .memory;
    }
}

/// Where a record type's records live (`pub const durability = .memory;`).
pub const Durability = enum { disk, memory };

fn tableOf(comptime T: type) []const u8 {
    comptime {
        if (@hasDecl(T, "table")) return T.table;
        const full = @typeName(T);
        const short = full[if (std.mem.lastIndexOfScalar(u8, full, '.')) |i| i + 1 else 0..];
        return host.errorCode(short);
    }
}

fn prefixOf(comptime T: type) []const u8 {
    comptime {
        if (@hasDecl(T, "id_prefix")) return T.id_prefix;
        const t = tableOf(T);
        return t[0..@min(3, t.len)];
    }
}

/// One page of `Ctx.query`.
pub fn Page(comptime T: type) type {
    return struct {
        items: []T,
        /// Pass as `.after` for the next page; null on the last. Return it as the op's
        /// `next_cursor`. Opaque, but not secret: it holds the last record's id and the
        /// member the query orders by.
        next: ?[]const u8,
    };
}

/// A condition for `Ctx.query` that holds only when `value` is not null: an optional
/// filter. `.where = .{ .customer_id = bf.given(in.customer_id) }`.
pub fn given(value: anytype) Given(@TypeOf(value)) {
    return .{ .given = value };
}

pub fn Given(comptime T: type) type {
    if (@typeInfo(T) != .optional) @compileError("bifrost: bf.given takes an optional, not " ++ @typeName(T));
    return struct { given: T };
}

/// Whether records can be compared and ordered by a member of type `F`.
fn isScalar(comptime F: type) bool {
    return switch (@typeInfo(F)) {
        .int, .float, .bool, .@"enum" => true,
        .optional => |o| isScalar(o.child),
        else => F == []const u8,
    };
}

fn checkMember(comptime T: type, comptime field: []const u8, comptime what: []const u8) void {
    if (!@hasField(T, field)) @compileError("bifrost: " ++ what ++ " \"" ++ field ++ "\", which is not a field of " ++ @typeName(T) ++ " (rule query-unknown-field)");
    if (!isScalar(@FieldType(T, field))) @compileError("bifrost: " ++ what ++ " \"" ++ field ++ "\" of " ++ @typeName(T) ++ ", which is not a string, number, boolean or enum (rule query-field-type)");
}

/// `T.indexes` as the store takes them.
fn indexesOf(comptime T: type) []const host.queries.Index {
    comptime {
        if (!@hasDecl(T, "indexes")) return &.{};
        var out: []const host.queries.Index = &.{};
        for (T.indexes) |ix| {
            var names: host.queries.Index = &.{};
            for (ix) |f| {
                checkMember(T, @tagName(f), "an index on");
                names = names ++ .{@tagName(f)};
            }
            if (names.len == 0) @compileError("bifrost: " ++ @typeName(T) ++ " declares an index of no fields (rule query-unknown-field)");
            out = out ++ .{names};
        }
        return out;
    }
}

/// A change to every stored record of `Old`'s table, for `ServeOptions.migrations`:
/// needed when old records do not fit a type any more, i.e. a field was renamed, retyped
/// or added without a default. (A new field with a default needs none: old records read
/// as having it. Removed fields are ignored.)
///
///     // Keep the old shape next to the migration; it names the table it was stored in.
///     const InvoiceV1 = struct { pub const table = "invoice"; id: []const u8, total: f64 };
///     fn toCents(_: std.mem.Allocator, old: InvoiceV1) !Invoice {
///         return .{ .id = old.id, .total_cents = @round(old.total * 100) };
///     }
///     .migrations = &.{bf.migration("2027-01 invoice cents", InvoiceV1, Invoice, toCents)},
///
/// `change` gets an arena and the old record and returns `New`, or `?New` with null to
/// delete the record, or an error, which stops the start. It must depend on nothing else.
/// If `New` has another table, records move there with their ids. Add new migrations at
/// the end and never rename one; the oldest may be dropped once every database had them.
/// `<app> migrate --dry-run` tries them. Work that needs several tables at once is an
/// admin op (`runWith`).
pub fn migration(comptime name: []const u8, comptime Old: type, comptime New: type, comptime change: anytype) host.migrate.Migration {
    const table = comptime tableOf(Old);
    const to = comptime tableOf(New);
    if (comptime isMemory(Old) or isMemory(New)) @compileError("bifrost: migration \"" ++ name ++ "\" is for records in memory, which are gone after a restart (rule migration-memory)");
    return .{ .name = name, .table = table, .to = if (comptime std.mem.eql(u8, table, to)) null else to, .change = struct {
        fn f(_: ?*const anyopaque, arena: std.mem.Allocator, _: []const u8, record: []const u8) anyerror!?[]const u8 {
            const old = try std.json.parseFromSliceLeaky(Old, arena, record, .{ .allocate = .alloc_always, .ignore_unknown_fields = true });
            const r = change(arena, old);
            const new: ?New = if (@typeInfo(@TypeOf(r)) == .error_union) try r else r;
            return try encodeRecord(arena, new orelse return null);
        }
    }.f };
}

fn encodeRecord(arena: std.mem.Allocator, value: anytype) error{OutOfMemory}![]const u8 {
    return std.json.Stringify.valueAlloc(arena, value, .{});
}

fn decodeRecord(comptime T: type, arena: std.mem.Allocator, body: []const u8) FrameworkError!T {
    return std.json.parseFromSliceLeaky(T, arena, body, .{ .allocate = .alloc_always, .ignore_unknown_fields = true }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => {
            std.log.scoped(.bifrost).warn("a stored {s} record does not fit {s} ({s}): the type changed and needs a migration (bf.migration)", .{ comptime tableOf(T), @typeName(T), @errorName(err) });
            return error.StoreFailed;
        },
    };
}

/// `ops` entries are `.{ OpType, handler }` pairs or op files (`@import("ops/x.zig")`
/// exporting `pub const Op` and `pub fn handle`); see `contract.opOf`.
///
/// Serve the given operations over HTTP until the process stops, storing records in
/// the SQLite database at `options.db_path` (created if missing). Besides
/// `POST /op/{name}` this serves the discovery surface generated from the declarations:
/// `/_agent/ops[/{name}]`, `/openapi.json`, `/llms.txt`,
/// `/.well-known/agent-card.json` and MCP at `/mcp`. `options.info` names the app. `ops` is a tuple of
/// `.{ OpType, handlerFn }` pairs; each becomes `POST /op/{OpType.name}`.
pub fn serve(io: std.Io, gpa: std.mem.Allocator, comptime ops: anytype, options: host.ServeOptions) !void {
    const table = comptime routes(ops);
    const path = try gpa.dupeSentinel(u8, options.db_path, 0);
    defer gpa.free(path);
    var store = try host.Store.open(path);
    defer store.close();
    const descs = comptime contract.descriptors(ops);
    var info = options.info;
    var url_buf: [128]u8 = undefined;
    if (info.public_url == null) info.public_url = std.fmt.bufPrint(&url_buf, "http://{s}:{d}", .{ options.address, options.port }) catch null;
    const docs = try contract.build(gpa, ops, info, descs);
    defer contract.free(gpa, docs);
    const app: host.App = .{ .io = io, .routes = &table, .store = &store, .docs = docs, .allowed_origins = options.allowed_origins, .auto_approve = options.auto_approve, .auto_approve_except = options.auto_approve_except, .cost_budget = options.cost_budget, .caller_of = options.caller_of, .externals = options.externals };
    if (options.auto_approve) std.log.warn("AUTO-APPROVE is on: money/irreversible operations run without a human (conformance testing only)", .{});
    return host.serve(io, gpa, &app, options);
}

/// The app's entry point: `pub fn main(init: std.process.Init) !void { return bf.run(init, ops.all, .{...}); }`.
/// Subcommands (first argument):
/// - none or `serve`: serve HTTP (see `serve`). `serve --transport std_io` (or `httpz`)
///   overrides `options.transport`, e.g. to run the conformance suite on both.
/// - `contract`: print `{"ops":[descriptor...]}` (the `/_agent/ops` descriptors, each
///   with the op's `breaking` text) and exit; input for `bifrost contract diff`.
/// - `approvals [list [--all]]`: print pending (or all) approval documents, one JSON
///   per line. `approvals approve ID [--reason TEXT]` runs the waiting call (in the server, if one runs) and prints
///   the approval with its `response`; `approvals reject ID [--reason TEXT]` refuses it.
///   This is how a human decides: it works on the app's database directly and is not
///   reachable over HTTP, so an agent cannot approve its own request.
/// - `jobs [list [--all]]`: print queued and running (or all) job documents, one JSON
///   per line, from the database (a running job's `progress` is only served over HTTP,
///   by the process running it). `jobs cancel ID` cancels a queued job. Jobs themselves
///   run in `serve`.
/// - `call NAME [JSON | @FILE] [--key KEY] [--as SUBJECT]`: run one op (or admin op,
///   `runWith`) on the database and print its envelope (see `callCommand`).
/// - `migrate [--dry-run]`: apply `options.migrations` without serving, or try them and
///   undo it; one JSON line per migration. `serve` applies them by itself.
/// - `agents-md [--write FILE]`: print the generated AGENTS.md section, or splice it into
///   FILE between the `bifrost:begin`/`bifrost:end` markers (appending if absent).
pub fn run(init: std.process.Init, comptime ops: anytype, options: host.ServeOptions) !void {
    return runWith(init, ops, .{}, options);
}

/// `run`, with `admin_ops`: ops (same `.{ OpType, handlerFn }` shape) that only
/// `<app> call` runs, on the server's database, from a shell. They are not served
/// over HTTP or MCP and appear in no discovery document: for work an operator does
/// (loading demo data, repairs), which no caller should be able to reach.
pub fn runWith(init: std.process.Init, comptime ops: anytype, comptime admin_ops: anytype, options: host.ServeOptions) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const cmd: []const u8 = if (args.len > 1) args[1] else "serve";
    const out = std.Io.File.stdout();
    if (std.mem.eql(u8, cmd, "serve")) {
        var o = options;
        // SIGINT/SIGTERM: stop accepting, close live connections (1001), stop tasks.
        const sd = try init.arena.allocator().create(host.Shutdown);
        sd.* = .{};
        if (o.shutdown == null) {
            host.handleSignals(sd);
            o.shutdown = sd;
        }
        if (args.len == 4 and std.mem.eql(u8, args[2], "--transport")) {
            o.transport = std.meta.stringToEnum(host.TransportKind, args[3]) orelse {
                std.log.err("bifrost: unknown transport \"{s}\" (httpz or std_io)", .{args[3]});
                return error.InvalidArgument;
            };
        } else if (args.len > 2) {
            std.log.err("bifrost: usage: <app> serve [--transport httpz|std_io]", .{});
            return error.InvalidArgument;
        }
        return serve(init.io, init.gpa, ops, o);
    }
    if (std.mem.eql(u8, cmd, "contract")) {
        return out.writeStreamingAll(init.io, comptime contract.contractDoc(ops) ++ "\n");
    }
    if (std.mem.eql(u8, cmd, "call")) return callCommand(init, ops ++ admin_ops, options, args[2..]);
    if (std.mem.eql(u8, cmd, "approvals")) return approvalsCommand(init, ops, options, args[2..]);
    if (std.mem.eql(u8, cmd, "migrate")) return migrateCommand(init, options, args[2..]);
    if (std.mem.eql(u8, cmd, "jobs")) return jobsCommand(init, ops, options, args[2..]);
    if (std.mem.eql(u8, cmd, "agents-md")) {
        const arena = init.arena.allocator();
        const md = try contract.agentsMd(arena, ops, options.info);
        if (args.len == 4 and std.mem.eql(u8, args[2], "--write")) {
            const cwd = std.Io.Dir.cwd();
            const existing = cwd.readFileAlloc(init.io, args[3], arena, .limited(4 << 20)) catch |e| switch (e) {
                error.FileNotFound => "",
                else => return e,
            };
            const spliced = try contract.spliceAgentsMd(arena, existing, md);
            return cwd.writeFile(init.io, .{ .sub_path = args[3], .data = spliced });
        }
        if (args.len == 2) return out.writeStreamingAll(init.io, md);
    }
    try std.Io.File.stderr().writeStreamingAll(init.io, "usage: <app> [serve [--transport httpz|std_io] | contract | agents-md [--write FILE] | approvals [list [--all] | approve ID | reject ID] [--reason TEXT] | jobs [list [--all] | cancel ID] | migrate [--dry-run] | call NAME [JSON] [--key KEY] [--as SUBJECT]]\n");
    std.process.exit(2);
}

/// `<app> call NAME [JSON | @FILE] [--key KEY] [--as SUBJECT]`: run op NAME once on the app's
/// database, outside the server, and print its envelope (exit 1 when it fails). For
/// loading data and one-off jobs from a shell: what it does is traced as any call.
/// `--as` runs it as that caller, for ops with `.auth`. Run it while the server is
/// stopped, or accept that the server's live channel will not hear its notices.
fn callCommand(init: std.process.Init, comptime ops: anytype, options: host.ServeOptions, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const usage = "usage: <app> call NAME [JSON | @FILE] [--key KEY] [--as SUBJECT]\n";
    if (args.len == 0) {
        try std.Io.File.stderr().writeStreamingAll(init.io, usage);
        std.process.exit(2);
    }
    var body: []const u8 = "{}";
    var key: ?[]const u8 = null;
    var subject: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if ((std.mem.eql(u8, a, "--key") or std.mem.eql(u8, a, "--as")) and i + 1 < args.len) {
            if (a[2] == 'k') key = args[i + 1] else subject = args[i + 1];
            i += 1;
        } else if (i == 1) {
            body = if (a.len > 1 and a[0] == '@')
                try std.Io.Dir.cwd().readFileAlloc(init.io, a[1..], arena, .limited(64 << 20))
            else
                a;
        } else {
            try std.Io.File.stderr().writeStreamingAll(init.io, usage);
            std.process.exit(2);
        }
    }
    const table = comptime routes(ops);
    const path = try arena.dupeSentinel(u8, options.db_path, 0);
    var store = try host.Store.open(path);
    defer store.close();
    try needMigrated(init, &store, options);
    const app: host.App = .{ .io = init.io, .routes = &table, .store = &store, .externals = options.externals, .auto_approve = options.auto_approve, .hold_lock = true };
    const res = app.handle(arena, .{
        .method = .POST,
        .path = try std.fmt.allocPrint(arena, "/op/{s}", .{args[0]}),
        .body = body,
        .idempotency_key = key orelse try std.fmt.allocPrint(arena, "cli-{x}", .{std.hash.Wyhash.hash(0, body)}),
        .subject = subject,
        .caller = "cli",
    });
    try std.Io.File.stdout().writeStreamingAll(init.io, try std.mem.concat(arena, u8, &.{ res.body, "\n" }));
    if (res.status >= 300) std.process.exit(1);
}

fn migrateCommand(init: std.process.Init, options: host.ServeOptions, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const dry = args.len == 1 and std.mem.eql(u8, args[0], "--dry-run");
    if (args.len > 0 and !dry) {
        try std.Io.File.stderr().writeStreamingAll(init.io, "usage: <app> migrate [--dry-run]\n");
        std.process.exit(2);
    }
    var store = try host.Store.open(try arena.dupeSentinel(u8, options.db_path, 0));
    defer store.close();
    const now: i64 = @intCast(std.Io.Clock.real.now(init.io).nanoseconds);
    switch (try host.migrate.run(&store, init.gpa, arena, options.migrations, now, dry)) {
        .refused => |why| {
            try std.Io.File.stderr().writeStreamingAll(init.io, try std.fmt.allocPrint(arena, "{s}\n", .{why}));
            std.process.exit(1);
        },
        .applied => |all| for (all) |m| {
            const line = try std.json.Stringify.valueAlloc(arena, .{ .migration = m.name, .table = m.table, .read = m.read, .changed = m.changed, .deleted = m.deleted, .dry_run = dry }, .{});
            try std.Io.File.stdout().writeStreamingAll(init.io, try std.mem.concat(arena, u8, &.{ line, "\n" }));
        },
    }
}

/// Exit unless `store` has every migration of the app: this process would read and
/// write records in a shape the others do not have.
fn needMigrated(init: std.process.Init, store: *host.Store, options: host.ServeOptions) !void {
    const why = switch (try host.migrate.pending(store, init.arena.allocator(), options.migrations)) {
        .refused => |w| w,
        .todo => |t| if (t.len == 0) return else "the database lacks migrations of this version: start the server or run `<app> migrate` first",
    };
    try std.Io.File.stderr().writeStreamingAll(init.io, try std.mem.concat(init.arena.allocator(), u8, &.{ why, "\n" }));
    std.process.exit(1);
}

fn approvalsCommand(init: std.process.Init, comptime ops: anytype, options: host.ServeOptions, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const out = std.Io.File.stdout();
    const usage = "usage: <app> approvals [list [--all] | approve ID [--reason TEXT] | reject ID [--reason TEXT]]\n";
    const table = comptime routes(ops);
    const path = try arena.dupeSentinel(u8, options.db_path, 0);
    var store = try host.Store.open(path);
    defer store.close();
    try needMigrated(init, &store, options);
    const app: host.App = .{ .io = init.io, .routes = &table, .store = &store, .externals = options.externals, .hold_lock = true };

    const sub: []const u8 = if (args.len > 0) args[0] else "list";
    if (std.mem.eql(u8, sub, "list")) {
        const all = args.len > 1 and std.mem.eql(u8, args[1], "--all");
        for (try app.approvals(arena, !all)) |doc| try out.writeStreamingAll(init.io, try std.mem.concat(arena, u8, &.{ doc, "\n" }));
        return;
    }
    const approve = std.mem.eql(u8, sub, "approve");
    if ((approve or std.mem.eql(u8, sub, "reject")) and (args.len == 2 or (args.len == 4 and std.mem.eql(u8, args[2], "--reason")))) {
        const reason: ?[]const u8 = if (args.len == 4) args[3] else null;
        const doc = app.decideBeside(arena, args[1], approve, reason) catch |err| {
            const msg = switch (err) {
                error.ApprovalNotFound => "no such approval\n",
                error.ApprovalNotPending => "approval is not pending (already decided or expired)\n",
                else => return err,
            };
            try std.Io.File.stderr().writeStreamingAll(init.io, msg);
            std.process.exit(1);
        };
        try out.writeStreamingAll(init.io, try std.mem.concat(arena, u8, &.{ doc, "\n" }));
        if (try app.approvalFailure(arena, args[1])) |why| {
            try std.Io.File.stderr().writeStreamingAll(init.io, try std.mem.concat(arena, u8, &.{ "the call failed and nothing was applied; it can be approved again: ", why, "\n" }));
            std.process.exit(1);
        }
        return;
    }
    try std.Io.File.stderr().writeStreamingAll(init.io, usage);
    std.process.exit(2);
}

fn jobsCommand(init: std.process.Init, comptime ops: anytype, options: host.ServeOptions, args: []const [:0]const u8) !void {
    const arena = init.arena.allocator();
    const out = std.Io.File.stdout();
    const table = comptime routes(ops);
    const path = try arena.dupeSentinel(u8, options.db_path, 0);
    var store = try host.Store.open(path);
    defer store.close();
    const app: host.App = .{ .io = init.io, .routes = &table, .store = &store };

    const sub: []const u8 = if (args.len > 0) args[0] else "list";
    if (std.mem.eql(u8, sub, "list") and args.len <= 2) {
        const all = args.len == 2 and std.mem.eql(u8, args[1], "--all");
        for (try app.jobs(arena, !all)) |doc| try out.writeStreamingAll(init.io, try std.mem.concat(arena, u8, &.{ doc, "\n" }));
        return;
    }
    if (std.mem.eql(u8, sub, "cancel") and args.len == 2) {
        const doc = app.cancelJob(arena, args[1]) catch |err| {
            const msg = switch (err) {
                error.JobNotFound => "no such job\n",
                error.JobNotQueued => "job is not queued (already running or ended)\n",
                else => return err,
            };
            try std.Io.File.stderr().writeStreamingAll(init.io, msg);
            std.process.exit(1);
        };
        return out.writeStreamingAll(init.io, try std.mem.concat(arena, u8, &.{ doc, "\n" }));
    }
    try std.Io.File.stderr().writeStreamingAll(init.io, "usage: <app> jobs [list [--all] | cancel ID]\n");
    std.process.exit(2);
}

/// A running app task (`task`): long-running work outside any call, such as a
/// connection to an outside source whose values it writes with `feed` and publishes on
/// the live channel. Task code may do I/O (it is not an op; keep it outside `ops/`,
/// rule feed-in-ops), but only through `io()`, so it runs on `host.Sim` and norn.
pub const Task = struct {
    ctx: *host.TaskCtx,
    feed: Feed,

    /// The task's `Io`: sockets, files and sleeps go through it.
    pub fn io(t: *const Task) std.Io {
        return t.ctx.io;
    }

    pub fn gpa(t: *const Task) std.mem.Allocator {
        return t.ctx.gpa;
    }

    /// Memory for this turn of the task's loop; `turn` frees it.
    pub fn arena(t: *Task) std.mem.Allocator {
        return t.ctx.arena();
    }

    /// Free what `arena` handed out: call once per loop turn.
    pub fn turn(t: *Task) void {
        t.ctx.turn();
    }

    /// Wait `d`; `error.Canceled` when the server shuts down meanwhile, which the task
    /// returns (its `defer`s run: unsubscribe, disconnect).
    pub fn sleep(t: *const Task, d: std.Io.Duration) std.Io.Cancelable!void {
        return t.ctx.sleep(d);
    }

    /// Whether the server is shutting down (check it in a loop that does not sleep).
    pub fn stopping(t: *const Task) bool {
        return t.ctx.stopping();
    }

    /// The wall clock, Unix nanoseconds, from `Io`.
    pub fn now(t: *const Task) i64 {
        return t.ctx.now();
    }

    /// Connect to `host:port` (an IP address or a name to resolve), giving up after
    /// `timeout` with `error.Timeout`: Zig 0.17's threaded `Io` has no connect timeout
    /// of its own, and a peer behind a partition or a dead link otherwise takes the
    /// OS's SYN retries (a minute or more). `error.Canceled` when the server shuts
    /// down meanwhile.
    pub fn connect(t: *const Task, address: []const u8, port: u16, timeout: std.Io.Duration) !std.Io.net.Stream {
        const tio = t.ctx.io;
        const U = union(enum) { stream: anyerror!std.Io.net.Stream, timeout: std.Io.Cancelable!void };
        const Connect = struct {
            fn go(io_: std.Io, h: []const u8, p: u16) anyerror!std.Io.net.Stream {
                const opts: std.Io.net.IpAddress.ConnectOptions = .{ .mode = .stream };
                if (std.Io.net.IpAddress.parse(h, p)) |ip| return ip.connect(io_, opts) else |_| {}
                const name = try std.Io.net.HostName.init(h);
                return name.connect(io_, p, opts);
            }
            /// Cancel what is left, closing a stream that connected meanwhile.
            fn drain(sel: *std.Io.Select(U), io_: std.Io) void {
                while (sel.cancel()) |u| switch (u) {
                    .stream => |r| if (r) |st| st.close(io_) else |_| {},
                    .timeout => {},
                };
            }
        };
        var buf: [2]U = undefined;
        var sel: std.Io.Select(U) = .init(tio, &buf);
        try sel.concurrent(.stream, Connect.go, .{ tio, address, port });
        sel.concurrent(.timeout, Task.sleep, .{ t, timeout }) catch |err| {
            Connect.drain(&sel, tio);
            return err;
        };
        const first = sel.await() catch |err| {
            Connect.drain(&sel, tio);
            return err;
        };
        Connect.drain(&sel, tio);
        return switch (first) {
            .stream => |r| r,
            .timeout => |slept| {
                try slept;
                return error.Timeout;
            },
        };
    }

    /// Run `function(args...)` (which returns an error union) but give up after
    /// `timeout` with `error.Timeout`, canceling it: e.g. a read from a source that
    /// has gone quiet, `try t.within(.fromSeconds(2), std.Io.Reader.takeDelimiterInclusive, .{r, '\n'})`.
    /// The result must own no resource (a canceled call's result is dropped).
    /// `error.Canceled` when the server shuts down meanwhile.
    pub fn within(t: *const Task, timeout: std.Io.Duration, comptime function: anytype, args: std.meta.ArgsTuple(@TypeOf(function))) !Payload(@TypeOf(function)) {
        const P = Payload(@TypeOf(function));
        const U = union(enum) { value: anyerror!P, timeout: std.Io.Cancelable!void };
        const Call = struct {
            fn go(a: std.meta.ArgsTuple(@TypeOf(function))) anyerror!P {
                return @call(.auto, function, a);
            }
        };
        var buf: [2]U = undefined;
        var sel: std.Io.Select(U) = .init(t.ctx.io, &buf);
        try sel.concurrent(.value, Call.go, .{args});
        sel.concurrent(.timeout, Task.sleep, .{ t, timeout }) catch |err| {
            sel.cancelDiscard();
            return err;
        };
        const first = sel.await() catch |err| {
            sel.cancelDiscard();
            return err;
        };
        sel.cancelDiscard();
        return switch (first) {
            .value => |r| r,
            .timeout => |slept| {
                try slept;
                return error.Timeout;
            },
        };
    }

    fn Payload(comptime F: type) type {
        const R = @typeInfo(F).@"fn".return_type.?;
        return switch (@typeInfo(R)) {
            .error_union => |eu| eu.payload,
            else => R,
        };
    }

    /// The task's `data` (`TaskOptions.data`) as a `*const T`.
    pub fn data(t: *const Task, comptime T: type) *const T {
        return t.ctx.data(T);
    }
};

/// Options of `task`.
pub const TaskOptions = struct {
    restart: host.feed.Restart = .{},
    /// What the task reads through `Task.data` (its config); must outlive the server.
    data: ?*const anyopaque = null,
};

/// Declare an app task for `ServeOptions.tasks`:
/// `.tasks = &.{bf.task("ibkr", feeds.ibkr.run, .{ .data = &cfg })}`. `run` loops until
/// the server stops; an error restarts it after a backoff (`TaskOptions.restart`).
pub fn task(comptime name: []const u8, comptime run_fn: fn (*Task) anyerror!void, options: TaskOptions) host.Task {
    const Wrap = struct {
        fn go(ctx: *host.TaskCtx) anyerror!void {
            var t: Task = .{ .ctx = ctx, .feed = .{ .host = ctx.feed } };
            return run_fn(&t);
        }
    };
    return .{ .name = name, .run = Wrap.go, .restart = options.restart, .data = options.data };
}

/// Typed feed writes (`Task.feed`, `Harness.feed`): records written outside any call,
/// with no idempotency row and no trace, each batch in one transaction under the store
/// lock. Records still get new versions (a plan that read one goes `plan_stale`), and
/// read ops see them through `ctx.read` / `ctx.list` like any record.
pub const Feed = struct {
    host: host.Feed,

    /// Insert or replace record `id` of `T` (a batch of its own).
    pub fn put(f: Feed, comptime T: type, id: []const u8, value: T) !void {
        var b = try f.batch();
        defer b.deinit();
        try b.put(T, id, value);
        try b.commit();
    }

    /// Delete record `id` of `T` if there is one (a batch of its own).
    pub fn delete(f: Feed, comptime T: type, id: []const u8) !void {
        var b = try f.batch();
        defer b.deinit();
        try b.delete(T, id);
        try b.commit();
    }

    /// Record `id` of `T`, or null, decoded into `arena`.
    pub fn read(f: Feed, comptime T: type, arena: std.mem.Allocator, id: []const u8) !?T {
        f.host.store.mutex.lockUncancelable(f.host.io);
        const table = tableIn(f.host.store, T);
        f.host.store.mutex.unlock(f.host.io);
        const body = (try f.host.get(arena, table, id)) orelse return null;
        return try decodeRecord(T, arena, body);
    }

    /// Up to `limit` records of `T`, ordered by id, decoded into `arena`.
    pub fn list(f: Feed, comptime T: type, arena: std.mem.Allocator, limit: usize) ![]T {
        f.host.store.mutex.lockUncancelable(f.host.io);
        const table = tableIn(f.host.store, T);
        f.host.store.mutex.unlock(f.host.io);
        const bodies = try f.host.list(arena, table, limit);
        const out = try arena.alloc(T, bodies.len);
        for (bodies, out) |b, *o| o.* = try decodeRecord(T, arena, b);
        return out;
    }

    /// Several writes in one transaction: `var b = try feed.batch(); defer b.deinit();
    /// try b.put(...); try b.publish(...); try b.commit();`. Holds the store lock until
    /// `deinit`: no I/O in between.
    pub fn batch(f: Feed) !Batch {
        return .{ .host = try f.host.batch(), .arena_state = .init(f.host.gpa) };
    }

    /// Send `message` (any JSON-encodable value) now to every live connection
    /// subscribed to `topic` (all when null); `key` is what throttling merges on.
    pub fn publish(f: Feed, topic: ?[]const u8, key: ?[]const u8, message: anytype) !void {
        const text = try std.json.Stringify.valueAlloc(f.host.gpa, message, .{});
        defer f.host.gpa.free(text);
        f.host.publish(topic, key, text);
    }
};

/// A feed batch (`Feed.batch`).
pub const Batch = struct {
    host: host.feed.Batch,
    arena_state: std.heap.ArenaAllocator,

    pub fn put(b: *Batch, comptime T: type, id: []const u8, value: T) !void {
        const store = b.host.feed.store;
        try b.host.put(tableIn(store, T), id, try encodeRecord(b.arena_state.allocator(), value));
    }

    pub fn delete(b: *Batch, comptime T: type, id: []const u8) !void {
        try b.host.delete(tableIn(b.host.feed.store, T), id);
    }

    /// `Feed.publish`, sent once the batch commits.
    pub fn publish(b: *Batch, topic: ?[]const u8, key: ?[]const u8, message: anytype) !void {
        try b.host.publish(topic, key, try std.json.Stringify.valueAlloc(b.arena_state.allocator(), message, .{}));
    }

    pub fn commit(b: *Batch) !void {
        try b.host.commit();
    }

    /// Roll back unless committed and release the store lock.
    pub fn deinit(b: *Batch) void {
        b.host.deinit();
        b.arena_state.deinit();
    }
};

/// Loading an app's configuration file (`config.load`).
pub const config = struct {
    pub const Error = error{ ConfigInvalid, OutOfMemory } || std.Io.Dir.ReadFileAllocError;

    /// Read `path` (ZON when it ends in `.zon`, else JSON) into `T`, then apply
    /// environment overrides: `PREFIX_SECTION__KEY=value` sets member `key` of member
    /// `section` (any depth, `__` between names, uppercase). Strings are taken as they
    /// are, numbers and booleans parsed, slices of strings split on commas. A missing
    /// file gives `T`'s defaults when every member has one. Errors are logged with the
    /// file or variable they come from. Allocates in `arena` (keep it for the
    /// process's life).
    pub fn load(comptime T: type, io: std.Io, arena: std.mem.Allocator, env: *const std.process.Environ.Map, path: []const u8, comptime prefix: []const u8) Error!T {
        var value: T = blk: {
            const text = std.Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(16 << 20)) catch |err| switch (err) {
                error.FileNotFound => break :blk std.json.parseFromSliceLeaky(T, arena, "{}", .{}) catch {
                    std.log.err("config: {s} not found, and {s} has members without defaults", .{ path, @typeName(T) });
                    return error.ConfigInvalid;
                },
                else => |e| return e,
            };
            if (std.mem.endsWith(u8, path, ".zon")) {
                const src = try arena.dupeSentinel(u8, text, 0);
                var diag: std.zon.parse.Diagnostics = undefined;
                break :blk std.zon.parse.fromSlice(T, .{ .gpa = arena, .arena = arena, .source = src, .diagnostics = &diag }) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ParseZon => {
                        diag.log(path);
                        return error.ConfigInvalid;
                    },
                };
            }
            break :blk std.json.parseFromSliceLeaky(T, arena, text, .{ .allocate = .alloc_always }) catch |err| {
                std.log.err("config: {s}: {s}", .{ path, @errorName(err) });
                return error.ConfigInvalid;
            };
        };
        try override(T, &value, arena, env, prefix, true);
        return value;
    }

    fn override(comptime T: type, v: *T, arena: std.mem.Allocator, env: *const std.process.Environ.Map, comptime name: []const u8, comptime top: bool) Error!void {
        switch (@typeInfo(T)) {
            .@"struct" => |st| inline for (st.field_names) |fname| {
                const up = comptime upper(fname);
                // PREFIX_SECTION, then PREFIX_SECTION__KEY: the prefix is joined by one
                // underscore, member names by two.
                try override(@FieldType(T, fname), &@field(v.*, fname), arena, env, name ++ (if (top) "_" else "__") ++ up, false);
            },
            else => {
                const text = env.get(name) orelse return;
                v.* = parseScalar(T, arena, text) catch {
                    std.log.err("config: {s}={s} is not a {s}", .{ name, text, @typeName(T) });
                    return error.ConfigInvalid;
                };
            },
        }
    }

    fn upper(comptime s: []const u8) []const u8 {
        comptime {
            var out: [s.len]u8 = undefined;
            for (s, 0..) |c, i| out[i] = std.ascii.toUpper(c);
            const final = out;
            return &final;
        }
    }

    fn parseScalar(comptime T: type, arena: std.mem.Allocator, text: []const u8) !T {
        if (T == []const u8) return try arena.dupe(u8, text);
        switch (@typeInfo(T)) {
            .int => return std.fmt.parseInt(T, std.mem.trim(u8, text, " "), 10),
            .float => return std.fmt.parseFloat(T, std.mem.trim(u8, text, " ")),
            .bool => {
                if (std.mem.eql(u8, text, "true") or std.mem.eql(u8, text, "1")) return true;
                if (std.mem.eql(u8, text, "false") or std.mem.eql(u8, text, "0")) return false;
                return error.InvalidCharacter;
            },
            .optional => |o| return @as(T, try parseScalar(o.child, arena, text)),
            .@"enum" => return std.meta.stringToEnum(T, text) orelse error.InvalidCharacter,
            .pointer => |ptr| if (ptr.size == .slice and ptr.child != u8) {
                var parts: std.ArrayList(ptr.child) = .empty;
                var it = std.mem.splitScalar(u8, text, ',');
                while (it.next()) |p| {
                    const t = std.mem.trim(u8, p, " ");
                    if (t.len == 0) continue;
                    try parts.append(arena, try parseScalar(ptr.child, arena, t));
                }
                return parts.items;
            } else @compileError("config: unsupported member type " ++ @typeName(T)),
            else => @compileError("config: unsupported member type " ++ @typeName(T)),
        }
    }
};

/// The comptime routing table for `ops` (same tuple as `serve`). Exposed so tests can
/// drive an app through `host.App.handle` without a socket.
pub fn routes(comptime ops: anytype) [ops.len]host.Route {
    comptime {
        // Pairwise name checks and string compares grow with ops.len squared.
        @setEvalBranchQuota(10_000 + ops.len * ops.len * 2_000);
        var table: [ops.len]host.Route = undefined;
        for (ops, 0..) |entry, i| {
            const O = contract.opOf(entry);
            checkHandler(O, @TypeOf(contract.handlerOf(entry)));
            for (table[0..i]) |prev| {
                if (std.mem.eql(u8, prev.name, O.name))
                    @compileError("bifrost: op \"" ++ O.name ++ "\" is served twice (rule op-unique)");
                if (std.mem.eql(u8, contract.toolName(prev.name), contract.toolName(O.name)))
                    @compileError("bifrost: ops \"" ++ prev.name ++ "\" and \"" ++ O.name ++ "\" both become MCP tool \"" ++
                        contract.toolName(O.name) ++ "\" (rule mcp-tool-unique)");
            }
            table[i] = .{
                .name = O.name,
                .call = Adapter(O, contract.handlerOf(entry)).call,
                .idempotency_key_required = O.idempotency_mode == .key_required,
                .gated_effects = gatedEffects(O),
                .reads_only = readsOnly(O),
                .job = O.job,
                .cost = O.cost orelse 0,
                .http = O.http,
                .auth = O.auth,
                .context = O.context,
                .trace = O.trace,
                .live = O.live,
                .every_ns = if (O.every_ms) |ms| @as(i64, ms) * std.time.ns_per_ms else null,
            };
        }
        if (host.rest.duplicate(&table)) |pair|
            @compileError("bifrost: ops \"" ++ table[pair[0]].name ++ "\" and \"" ++ table[pair[1]].name ++ "\" both bind " ++
                @tagName(table[pair[1]].http.?.method) ++ " " ++ table[pair[1]].http.?.path ++ " (rule http-route-duplicate)");
        for (ops) |entry| {
            const O = contract.opOf(entry);
            for (@typeInfo(@TypeOf(O.next)).@"struct".field_names) |err| {
                for (O.hints(err)) |h| {
                    for (ops) |other| {
                        if (std.mem.eql(u8, contract.opOf(other).name, h.op)) break;
                    } else @compileError("bifrost: op \"" ++ O.name ++ "\" points error." ++ err ++ " to \"" ++
                        h.op ++ "\", which is not served (rule next-unknown-op)");
                }
            }
        }
        const final = table;
        return final;
    }
}

/// The declared effects of `O` that need a human's approval.
fn readsOnly(comptime O: type) bool {
    comptime {
        for (O.declared_effects) |e| if (e != .read) return false;
        return true;
    }
}

fn gatedEffects(comptime O: type) []const host.EffectKind {
    comptime {
        var out: []const host.EffectKind = &.{};
        for (O.declared_effects) |e| switch (e) {
            .money => out = out ++ &[_]host.EffectKind{.money},
            .irreversible => out = out ++ &[_]host.EffectKind{.irreversible},
            else => {},
        };
        return out;
    }
}

/// Turns a host call into a typed handler call: decode, run, encode, map errors.
fn Adapter(comptime O: type, comptime handler: anytype) type {
    return struct {
        fn call(c: *const host.Call) host.Outcome {
            var ctx: Ctx = .{ .arena = c.arena, .mode = c.mode, .tx = c.tx, .declared = O.declared_effects, .now_ns = c.now_ns };
            const input = switch (decodeCall(O.Input, c.arena, c.body, &ctx)) {
                .ok => |v| v,
                .err => |p| return .{ .err = p },
            };
            // A job's start only checks the input; the job runs the handler later.
            if (c.validate_only) return .{ .ok = .{ .data = "null" } };
            const output = handler(&ctx, input) catch |err| {
                var p = problemFor(O, err);
                if (ctx.detail) |d| p.detail = d;
                return .{ .err = p };
            };
            if (comptime O.has_cursor) {
                const data = std.json.Stringify.valueAlloc(c.arena, WithoutCursor(O.Output){ .v = output }, .{}) catch
                    return .{ .err = internal("Out of memory encoding the output", true) };
                return .{ .ok = .{ .data = data, .next_cursor = output.next_cursor } };
            }
            const data = std.json.Stringify.valueAlloc(c.arena, output, .{}) catch
                return .{ .err = internal("Out of memory encoding the output", true) };
            return .{ .ok = .{ .data = data } };
        }
    };
}

/// Serialises an output struct without its `next_cursor` member.
fn WithoutCursor(comptime T: type) type {
    return struct {
        v: T,
        pub fn jsonStringify(self: @This(), jw: anytype) !void {
            try jw.beginObject();
            inline for (@typeInfo(T).@"struct".field_names) |n| {
                if (comptime std.mem.eql(u8, n, "next_cursor")) continue;
                try jw.objectField(n);
                try jw.write(@field(self.v, n));
            }
            try jw.endObject();
        }
    };
}

fn Decoded(comptime T: type) type {
    return union(enum) { ok: T, err: host.Problem };
}

/// Decode `body` as `T`: JSON syntax first, then `schema.check` for a JSON Pointer to
/// the first bad member, then the typed parse.
fn decode(comptime T: type, arena: std.mem.Allocator, body: []const u8) Decoded(T) {
    return decodeCall(T, arena, body, null);
}

/// `decode`, taking the host's `_caller` and `_request` members out of the input into
/// `ctx` first (they are not part of `T`).
fn decodeCall(comptime T: type, arena: std.mem.Allocator, body: []const u8, ctx: ?*Ctx) Decoded(T) {
    var value = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch |err| return .{ .err = switch (err) {
        error.OutOfMemory => internal("Out of memory decoding the input", true),
        error.DuplicateField => badInput("", "a member appears twice"),
        else => badInput("", "the body is not valid JSON; send a JSON object matching the op's input schema"),
    } };
    if (ctx) |cx| if (value == .object) {
        if (value.object.fetchOrderedRemove(host.caller_member)) |kv| {
            if (kv.value == .string) cx.subject = kv.value.string;
        }
        if (value.object.fetchOrderedRemove(host.request_member)) |kv| if (kv.value == .object) {
            const r = kv.value.object;
            const str = struct {
                fn f(o: std.json.ObjectMap, k: []const u8) ?[]const u8 {
                    const v = o.get(k) orelse return null;
                    return if (v == .string) v.string else null;
                }
                fn n(o: std.json.ObjectMap, k: []const u8) u64 {
                    const v = o.get(k) orelse return 0;
                    return if (v == .integer and v.integer > 0) @intCast(v.integer) else 0;
                }
            };
            cx.info = .{
                .peer = str.f(r, "peer"),
                .client_ip = str.f(r, "client_ip"),
                .proxied = if (r.get("proxied")) |v| v == .bool and v.bool else false,
                .headers = if (r.get("headers")) |h| (if (h == .object) h.object else null) else null,
                .online = str.n(r, "online"),
                .active_day = str.n(r, "active_day"),
            };
        };
    };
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
        error.InvalidCursor => host.invalidCursor(),
        error.EffectNotDeclared => internal("Handler wrote without declaring .write", false),
    };
    return switch (err) {
        error.OutOfMemory => internal("Out of memory", true),
        error.StoreFailed => internal("Store failed", true),
        error.ExternalFailed => internal("External call failed", true),
        error.InvalidCursor => host.invalidCursor(),
        error.EffectNotDeclared => internal("Handler wrote without declaring .write", false),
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
    _ = json_mod;
    _ = schema;
    _ = untrusted_mod;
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
        var store = try host.Store.open(":memory:");
        defer store.close();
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
    // rule untrusted-in-input:
    // _ = op(.{ .name = "x.y", .doc = "d", .effects = &.{.read}, .Input = struct { a: Untrusted([]const u8) }, .Output = struct {}, .Errors = error{} });
    try std.testing.expect(comptime pointerResolves(struct { a: []const struct { b: ?u8 } }, "/a/0/b"));
    try std.testing.expect(!comptime pointerResolves(struct { a: []const struct { b: u8 } }, "/a/x/b"));
    try std.testing.expect(!comptime pointerResolves(struct { a: u8 }, "/b"));
}

/// A tiny stateful app for store, plan/commit and idempotency tests.
const counter_app = struct {
    const Counter = struct {
        pub const id_prefix = "ctr";
        id: []const u8 = "",
        n: i64,
    };

    const Create = op(.{
        .name = "counter.create",
        .doc = "Create a counter at zero.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct {},
        .Output = struct { id: []const u8, again: []const u8 },
        .Errors = error{},
    });

    fn create(ctx: *Ctx, _: Create.Input) Create.Result {
        const id = try ctx.insert(Counter, .{ .n = 0 });
        // A plan must see its own write.
        const again = (try ctx.read(Counter, id)).?;
        return .{ .id = id, .again = again.id };
    }

    const Bump = op(.{
        .name = "counter.bump",
        .doc = "Add one to a counter.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct { id: []const u8 },
        .Output = struct { n: i64 },
        .Errors = error{CounterNotFound},
    });

    fn bump(ctx: *Ctx, in: Bump.Input) Bump.Result {
        var c = (try ctx.read(Counter, in.id)) orelse return error.CounterNotFound;
        c.n += 1;
        ctx.update(Counter, in.id, c) catch |err| return switch (err) {
            error.NotFound => error.CounterNotFound,
            else => |e| e,
        };
        return .{ .n = c.n };
    }

    const Get = op(.{
        .name = "counter.get",
        .doc = "Read a counter.",
        .effects = &.{.read},
        .Input = struct { id: []const u8 },
        .Output = struct { n: ?i64 },
        .Errors = error{},
    });

    fn get(ctx: *Ctx, in: Get.Input) Get.Result {
        return .{ .n = if (try ctx.read(Counter, in.id)) |c| c.n else null };
    }

    const Sneaky = op(.{
        .name = "counter.sneaky",
        .doc = "A read-only op that writes anyway (a bug).",
        .effects = &.{.read},
        .Input = struct {},
        .Output = struct {},
        .Errors = error{},
    });

    fn sneaky(ctx: *Ctx, _: Sneaky.Input) Sneaky.Result {
        _ = try ctx.insert(Counter, .{ .n = 0 });
        return .{};
    }

    const table = routes(.{ .{ Create, create }, .{ Bump, bump }, .{ Get, get }, .{ Sneaky, sneaky } });

    const Harness = struct {
        arena_state: std.heap.ArenaAllocator,
        store: host.Store,
        sim: host.Sim = .init(0),

        fn init() !Harness {
            return .{ .arena_state = .init(std.testing.allocator), .store = try host.Store.open(":memory:") };
        }

        fn deinit(h: *Harness) void {
            h.store.close();
            h.arena_state.deinit();
        }

        const Reply = struct { status: u16, env: std.json.ObjectMap, replayed: bool };

        fn post(h: *Harness, path: []const u8, query: []const u8, key: ?[]const u8, body: []const u8) !Reply {
            const arena = h.arena_state.allocator();
            const app: host.App = .{ .io = h.sim.io(), .routes = &table, .store = &h.store };
            const res = app.handle(arena, .{ .method = .POST, .path = path, .query = query, .body = body, .idempotency_key = key });
            const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{});
            return .{ .status = res.status, .env = v.object, .replayed = res.replayed };
        }

        fn countOf(h: *Harness, id: []const u8) !?i64 {
            const body = try std.fmt.allocPrint(h.arena_state.allocator(), "{{\"id\":\"{s}\"}}", .{id});
            const r = try h.post("/op/counter.get", "", null, body);
            return switch (r.env.get("data").?.object.get("n").?) {
                .integer => |n| n,
                else => null,
            };
        }
    };
};

const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;

test "store: live insert, read, update" {
    var h = try counter_app.Harness.init();
    defer h.deinit();
    const c = try h.post("/op/counter.create", "", "k1", "{}");
    try expectEqual(@as(u16, 200), c.status);
    const id = c.env.get("data").?.object.get("id").?.string;
    try std.testing.expect(std.mem.startsWith(u8, id, "ctr_"));
    try expectEqualStrings(id, c.env.get("data").?.object.get("again").?.string);
    try expectEqual(@as(?i64, 0), try h.countOf(id));

    const body = try std.fmt.allocPrint(h.arena_state.allocator(), "{{\"id\":\"{s}\"}}", .{id});
    const b = try h.post("/op/counter.bump", "", "b1", body);
    try expectEqual(@as(i64, 1), b.env.get("data").?.object.get("n").?.integer);
    try expectEqual(@as(?i64, 1), try h.countOf(id));
}

test "plan applies nothing; commit applies the same ids once" {
    var h = try counter_app.Harness.init();
    defer h.deinit();
    const p = try h.post("/op/counter.create", "mode=plan", "k1", "{}");
    try expectEqual(@as(u16, 200), p.status);
    const id = p.env.get("data").?.object.get("id").?.string;
    try expectEqualStrings(id, p.env.get("data").?.object.get("again").?.string);
    const plan = p.env.get("plan").?.object;
    const effect = plan.get("effects").?.array.items[0].object;
    try expectEqualStrings("insert", effect.get("kind").?.string);
    try expectEqualStrings("counter", effect.get("target").?.string);
    try std.testing.expect(std.mem.endsWith(u8, effect.get("summary").?.string, id));
    try std.testing.expect(std.mem.endsWith(u8, plan.get("expires_at").?.string, "Z"));
    try expectEqual(@as(?i64, null), try h.countOf(id));

    const token = plan.get("commit_token").?.string;
    const commit_body = try std.fmt.allocPrint(h.arena_state.allocator(), "{{\"commit_token\":\"{s}\"}}", .{token});
    const c = try h.post("/op/counter.create/commit", "", "k1", commit_body);
    try expectEqual(@as(u16, 200), c.status);
    try expectEqualStrings(id, c.env.get("data").?.object.get("id").?.string);
    try expectEqual(@as(?i64, 0), try h.countOf(id));

    const again = try h.post("/op/counter.create/commit", "", "k1", commit_body);
    // Sent again with its key, as after a lost answer: the stored response.
    try expectEqual(@as(u16, 200), again.status);
    try std.testing.expect(again.replayed);
    try expectEqualStrings(id, again.env.get("data").?.object.get("id").?.string);
    // With another key the token is used up.
    const other = try h.post("/op/counter.create/commit", "", "k2", commit_body);
    try expectEqual(@as(u16, 410), other.status);
    try expectEqualStrings("plan_expired", other.env.get("error").?.object.get("code").?.string);

    // A live retry with the plan's key and body replays the committed response.
    const live = try h.post("/op/counter.create", "", "k1", "{}");
    try std.testing.expect(live.replayed);
    try expectEqualStrings(id, live.env.get("data").?.object.get("id").?.string);
}

test "commit is 409 plan_stale when data the plan read changed" {
    var h = try counter_app.Harness.init();
    defer h.deinit();
    const arena = h.arena_state.allocator();
    const id = (try h.post("/op/counter.create", "", "k1", "{}")).env.get("data").?.object.get("id").?.string;
    const body = try std.fmt.allocPrint(arena, "{{\"id\":\"{s}\"}}", .{id});

    const p = try h.post("/op/counter.bump", "mode=plan", "plan-key", body);
    try expectEqual(@as(i64, 1), p.env.get("data").?.object.get("n").?.integer);
    _ = try h.post("/op/counter.bump", "", "other-key", body);
    try expectEqual(@as(?i64, 1), try h.countOf(id));

    const token = p.env.get("plan").?.object.get("commit_token").?.string;
    const c = try h.post("/op/counter.bump/commit", "", "plan-key", try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{token}));
    try expectEqual(@as(u16, 409), c.status);
    const e = c.env.get("error").?.object;
    try expectEqualStrings("plan_stale", e.get("code").?.string);
    try expectEqualStrings("counter.bump", e.get("next").?.array.items[0].object.get("op").?.string);
    try expectEqual(@as(?i64, 1), try h.countOf(id));
}

test "commit checks token, op and key" {
    var h = try counter_app.Harness.init();
    defer h.deinit();
    const p = try h.post("/op/counter.create", "mode=plan", "k1", "{}");
    const token = p.env.get("plan").?.object.get("commit_token").?.string;
    const body = try std.fmt.allocPrint(h.arena_state.allocator(), "{{\"commit_token\":\"{s}\"}}", .{token});

    try expectEqual(@as(u16, 410), (try h.post("/op/counter.create/commit", "", "k1", "{\"commit_token\":\"ct_nope\"}")).status);
    try expectEqual(@as(u16, 400), (try h.post("/op/counter.create/commit", "", "k1", "{}")).status);
    try expectEqual(@as(u16, 400), (try h.post("/op/counter.create/commit", "", "k2", body)).status);
    try expectEqual(@as(u16, 428), (try h.post("/op/counter.create/commit", "", null, body)).status);
    try expectEqual(@as(u16, 400), (try h.post("/op/counter.bump/commit", "", "k1", body)).status);
    try expectEqual(@as(u16, 200), (try h.post("/op/counter.create/commit", "", "k1", body)).status);
}

test "idempotency: replay with the same body, 422 with a different one" {
    var h = try counter_app.Harness.init();
    defer h.deinit();
    const first = try h.post("/op/counter.create", "", "k1", "{}");
    try std.testing.expect(!first.replayed);
    const second = try h.post("/op/counter.create", "", "k1", "{}");
    try std.testing.expect(second.replayed);
    // Same stored response, but under the replay's own trace id (contract section 6).
    try std.testing.expect(!std.mem.eql(u8, first.env.get("trace").?.string, second.env.get("trace").?.string));
    try expectEqualStrings(first.env.get("data").?.object.get("id").?.string, second.env.get("data").?.object.get("id").?.string);
    const other = try h.post("/op/counter.create", "", "k1", "{ }");
    try expectEqual(@as(u16, 422), other.status);
    try expectEqualStrings("idempotency_key_reused", other.env.get("error").?.object.get("code").?.string);
    // The same key on another op is independent: no 422 reuse, the op runs (and 422s on its own).
    const bump = try h.post("/op/counter.bump", "", "k1", "{\"id\":\"x\"}");
    try expectEqualStrings("counter_not_found", bump.env.get("error").?.object.get("code").?.string);
}

test "domain errors are not stored for replay; undeclared writes are 500" {
    var h = try counter_app.Harness.init();
    defer h.deinit();
    const miss = try h.post("/op/counter.bump", "", "k1", "{\"id\":\"ctr_missing\"}");
    try expectEqual(@as(u16, 422), miss.status);
    try std.testing.expect(!(try h.post("/op/counter.bump", "", "k1", "{\"id\":\"ctr_missing\"}")).replayed);

    const s = try h.post("/op/counter.sneaky", "", null, "{}");
    try expectEqual(@as(u16, 500), s.status);
    try std.testing.expect(!s.env.get("error").?.object.get("retryable").?.bool);
}

fn expectJson(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |err| {
        std.debug.print("invalid JSON ({s}):\n{s}\n", .{ @errorName(err), text });
        return err;
    };
}

test "contract: per-op documents are valid JSON with the declared facts" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const G = test_app.Greet;

    const d = (try expectJson(arena, comptime contract.descriptor(G))).object;
    try expectEqualStrings("greet.say", d.get("name").?.string);
    try expectEqualStrings("none", d.get("idempotency").?.string);
    const err0 = d.get("errors").?.array.items[0].object;
    try expectEqualStrings("name_too_long", err0.get("code").?.string);
    try std.testing.expect(err0.get("path") == null);
    try std.testing.expect(d.get("input_schema").?.object.get("additionalProperties").?.bool == false);
    try expectEqualStrings("greet.shorten", err0.get("next").?.array.items[0].object.get("op").?.string);

    const keyed = (try expectJson(arena, comptime contract.mcpTool(counter_app.Bump))).object;
    try expectEqualStrings("counter_bump", keyed.get("name").?.string);
    try expectEqualStrings(counter_app.Bump.input_schema, try std.json.Stringify.valueAlloc(arena, keyed.get("inputSchema").?, .{}));
    try std.testing.expect(!keyed.get("annotations").?.object.get("readOnlyHint").?.bool);
    const ro = (try expectJson(arena, comptime contract.mcpTool(counter_app.Get))).object;
    try std.testing.expect(ro.get("annotations").?.object.get("readOnlyHint").?.bool);
    try std.testing.expect(ro.get("inputSchema").?.object.get("properties").?.object.get("idempotency_key") == null);

    _ = try expectJson(arena, comptime "{" ++ contract.openapiPaths(counter_app.Bump) ++ "}");
    _ = try expectJson(arena, comptime contract.skill(G));
    try expectEqualStrings("\"a\\\"b\\\\c\\nd\\u0001\"", comptime contract.str("a\"b\\c\nd\x01"));
}

test "contract.build: OpenAPI, agent card, llms.txt and MCP tools" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ops = .{ .{ counter_app.Create, counter_app.create }, .{ counter_app.Bump, counter_app.bump } };
    const descs = comptime contract.descriptors(ops);
    const docs = try contract.build(std.testing.allocator, ops, .{ .name = "Count \"er\"", .description = "Counts.", .public_url = "http://x" }, descs);
    defer contract.free(std.testing.allocator, docs);

    const oa = (try expectJson(arena, docs.openapi)).object;
    try expectEqualStrings("3.1.0", oa.get("openapi").?.string);
    try expectEqualStrings("Count \"er\"", oa.get("info").?.object.get("title").?.string);
    const paths = oa.get("paths").?.object;
    try std.testing.expect(paths.get("/op/counter.bump") != null);
    try std.testing.expect(paths.get("/op/counter.bump/commit") != null);

    const card = (try expectJson(arena, docs.agent_card)).object;
    try expectEqual(@as(usize, 2), card.get("skills").?.array.items.len);
    try expectEqualStrings("http://x", card.get("url").?.string);
    try expectEqual(@as(usize, 2), (try expectJson(arena, docs.mcp_tools)).array.items.len);
    try expectEqual(@as(usize, 2), (try expectJson(arena, docs.ops_index)).array.items.len);
    try std.testing.expect(std.mem.indexOf(u8, docs.llms, "- [counter.bump](/_agent/ops/counter.bump): Add one to a counter.\n") != null);
}

const DocsHarness = struct {
    h: counter_app.Harness,
    docs: host.Docs,
    descs: []const host.Descriptor,

    const ops = .{ .{ counter_app.Create, counter_app.create }, .{ counter_app.Bump, counter_app.bump }, .{ counter_app.Get, counter_app.get }, .{ counter_app.Sneaky, counter_app.sneaky } };

    fn init(self: *DocsHarness) !void {
        self.h = try counter_app.Harness.init();
        self.descs = comptime contract.descriptors(ops);
        self.docs = try contract.build(std.testing.allocator, ops, .{ .name = "counters" }, self.descs);
    }

    fn deinit(self: *DocsHarness) void {
        contract.free(std.testing.allocator, self.docs);
        self.h.deinit();
    }

    fn send(self: *DocsHarness, method: host.Request.Method, path: []const u8, body: []const u8, origin: ?[]const u8) !struct { u16, []const u8 } {
        const app: host.App = .{ .io = std.testing.io, .routes = &counter_app.table, .store = &self.h.store, .docs = self.docs };
        const res = app.handle(self.h.arena_state.allocator(), .{ .method = method, .path = path, .body = body, .origin = origin });
        return .{ res.status, res.body };
    }

    fn rpc(self: *DocsHarness, body: []const u8) !std.json.ObjectMap {
        const status, const out = try self.send(.POST, "/mcp", body, null);
        try expectEqual(@as(u16, 200), status);
        return (try expectJson(self.h.arena_state.allocator(), out)).object;
    }
};

test "host serves the discovery documents" {
    var d: DocsHarness = undefined;
    try d.init();
    defer d.deinit();
    for ([_][]const u8{ "/openapi.json", "/.well-known/agent-card.json", "/_agent/ops", "/_agent/ops/counter.bump" }) |p| {
        const status, const body = try d.send(.GET, p, "", null);
        try expectEqual(@as(u16, 200), status);
        _ = try expectJson(d.h.arena_state.allocator(), body);
    }
    const s1, const llms = try d.send(.GET, "/llms.txt", "", null);
    try expectEqual(@as(u16, 200), s1);
    try std.testing.expect(std.mem.startsWith(u8, llms, "# counters\n"));
    const s2, _ = try d.send(.GET, "/_agent/ops/counter.bmp", "", null);
    try expectEqual(@as(u16, 404), s2);
    const s3, _ = try d.send(.GET, "/nope", "", null);
    try expectEqual(@as(u16, 404), s3);
}

test "MCP: initialize, list, call, errors" {
    var d: DocsHarness = undefined;
    try d.init();
    defer d.deinit();
    const arena = d.h.arena_state.allocator();

    const init_res = (try d.rpc("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":\"2025-06-18\"}}")).get("result").?.object;
    try expectEqualStrings("2025-06-18", init_res.get("protocolVersion").?.string);
    try expectEqualStrings("counters", init_res.get("serverInfo").?.object.get("name").?.string);

    const n_status, _ = try d.send(.POST, "/mcp", "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}", null);
    try expectEqual(@as(u16, 202), n_status);

    const tools = (try d.rpc("{\"jsonrpc\":\"2.0\",\"id\":\"a\",\"method\":\"tools/list\"}")).get("result").?.object.get("tools").?.array.items;
    try expectEqual(@as(usize, 4), tools.len);

    const no_key = (try d.rpc("{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/call\",\"params\":{\"name\":\"counter.create\",\"arguments\":{}}}")).get("result").?.object;
    try std.testing.expect(no_key.get("isError").?.bool);

    const created = (try d.rpc("{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"tools/call\",\"params\":{\"name\":\"counter_create\",\"arguments\":{},\"_meta\":{\"idempotency_key\":\"k\"}}}")).get("result").?.object;
    try std.testing.expect(!created.get("isError").?.bool);
    const id = created.get("structuredContent").?.object.get("id").?.string;
    try expectEqual(@as(?i64, 0), try d.h.countOf(id));

    const bump_req = try std.fmt.allocPrint(arena, "{{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":\"tools/call\",\"params\":{{\"name\":\"counter.bump\",\"arguments\":{{\"id\":\"{s}\",\"idempotency_key\":\"b\"}}}}}}", .{id});
    _ = try d.rpc(bump_req);
    _ = try d.rpc(bump_req); // replayed: no second bump
    try expectEqual(@as(?i64, 1), try d.h.countOf(id));

    const bad = (try d.rpc("{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"tools/call\",\"params\":{\"name\":\"counter.bump\",\"arguments\":{\"id\":\"x\",\"extra\":1,\"idempotency_key\":\"c\"}}}")).get("result").?.object;
    try std.testing.expect(bad.get("isError").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, bad.get("content").?.array.items[0].object.get("text").?.string, "invalid_input") != null);

    try expectEqual(@as(i64, -32602), (try d.rpc("{\"jsonrpc\":\"2.0\",\"id\":6,\"method\":\"tools/call\",\"params\":{\"name\":\"no.such\"}}")).get("error").?.object.get("code").?.integer);
    try expectEqual(@as(i64, -32601), (try d.rpc("{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"prompts/list\"}")).get("error").?.object.get("code").?.integer);
    const p_status, _ = try d.send(.POST, "/mcp", "{nope", null);
    try expectEqual(@as(u16, 400), p_status);
    const o_status, _ = try d.send(.POST, "/mcp", "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"ping\"}", "https://evil.example");
    try expectEqual(@as(u16, 403), o_status);
    const g_status, _ = try d.send(.GET, "/mcp", "", null);
    try expectEqual(@as(u16, 405), g_status);
}

const counter_ops = .{ .{ counter_app.Create, counter_app.create }, .{ counter_app.Bump, counter_app.bump }, .{ counter_app.Get, counter_app.get } };

test "sim: a plan expires when the simulated clock passes its TTL" {
    var h = try testing.Harness(counter_ops).init(std.testing.allocator);
    defer h.deinit();
    const p = try h.call("counter.create", .{}, .{ .mode = .plan, .key = "k1" });
    try expectEqualStrings("2026-01-01T00:05:00Z", p.plan().?.get("expires_at").?.string);
    h.advance(host.plan_ttl_ns - 1);
    const p2 = try h.call("counter.create", .{}, .{ .mode = .plan, .key = "k2" });
    try expectEqual(@as(u16, 200), (try h.commit("counter.create", p2, "k2")).status);
    h.advance(1);
    const late = try h.commit("counter.create", p, "k1");
    try expectEqual(@as(u16, 410), late.status);
    try expectEqualStrings("plan_expired", late.errorCode().?);
}

test "sim: the same seed gives byte-identical responses" {
    var bodies: [2][]const u8 = undefined;
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    for (&bodies) |*b| {
        var h = try testing.Harness(counter_ops).init(std.testing.allocator);
        defer h.deinit();
        const p = try h.call("counter.create", .{}, .{ .mode = .plan, .key = "k1" });
        const c = try h.commit("counter.create", p, "k1");
        b.* = try std.mem.concat(arena_state.allocator(), u8, &.{ p.body, c.body });
    }
    try expectEqualStrings(bodies[0], bodies[1]);
}

test "traces: every op call is recorded with its reads, decision and effects" {
    var h = try testing.Harness(counter_ops).init(std.testing.allocator);
    defer h.deinit();
    const c = try h.call("counter.create", .{}, .{ .key = "k1" });
    const id = c.data().?.object.get("id").?.string;
    h.advance(3 * std.time.ns_per_ms);
    const b = try h.call("counter.bump", .{ .id = id }, .{ .key = "b1" });

    // The contract's document.
    const ct = (try h.trace(b)).?.envelope;
    try expectEqualStrings(b.envelope.get("trace").?.string, ct.get("id").?.string);
    try expectEqualStrings("counter.bump", ct.get("op").?.string);
    try expectEqualStrings("call", ct.get("mode").?.string);
    try expectEqualStrings(id, ct.get("input").?.object.get("id").?.string);
    const cread = ct.get("reads").?.array.items[0].object;
    try expectEqualStrings("counter", cread.get("target").?.string);
    try expectEqualStrings(id, cread.get("key").?.string);
    try std.testing.expect(cread.get("version").? == .integer);
    try expectEqualStrings("ok", ct.get("decision").?.object.get("outcome").?.string);
    try expectEqual(@as(i64, 200), ct.get("decision").?.object.get("status").?.integer);
    try expectEqualStrings("update", ct.get("effects").?.array.items[0].object.get("kind").?.string);
    try expectEqual(@as(usize, 9), ct.count());

    // The replay record.
    const t = (try h.replayRecord(b)).?.envelope;
    try expectEqualStrings("counter.bump", t.get("op").?.string);
    try expectEqualStrings("live", t.get("mode").?.string);
    try expectEqualStrings(id, t.get("input").?.object.get("id").?.string);
    try expectEqualStrings("b1", t.get("idempotency_key").?.string);
    try std.testing.expect(t.get("replayable").?.bool);
    const read = t.get("reads").?.array.items[0].object;
    try expectEqualStrings("get", read.get("kind").?.string);
    try expectEqualStrings(id, read.get("id").?.string);
    try expectEqual(@as(i64, 0), read.get("record").?.object.get("n").?.integer);
    const decision = t.get("decision").?.object;
    try expectEqual(@as(i64, 200), decision.get("status").?.integer);
    try expectEqual(@as(i64, 1), decision.get("data").?.object.get("n").?.integer);
    try expectEqualStrings("update", t.get("effects").?.array.items[0].object.get("kind").?.string);
    try expectEqualStrings("2026-01-01T00:00:00Z", t.get("started_at").?.string);
    try expectEqual(@as(i64, 0), t.get("duration_ms").?.integer);

    // Domain errors, plans, commits and framework refusals are recorded too.
    const missing = try h.call("counter.bump", .{ .id = "ctr_nope" }, .{ .key = "b2" });
    const tm = (try h.trace(missing)).?.envelope.get("decision").?.object;
    try expectEqualStrings("error", tm.get("outcome").?.string);
    try expectEqualStrings("counter_not_found", tm.get("code").?.string);
    const p = try h.call("counter.create", .{}, .{ .mode = .plan, .key = "k2" });
    const tp = (try h.trace(p)).?.envelope;
    try expectEqualStrings("plan", tp.get("mode").?.string);
    try expectEqual(@as(usize, 0), tp.get("effects").?.array.items.len);
    const cm = try h.commit("counter.create", p, "k2");
    const tc = (try h.trace(cm)).?.envelope;
    try expectEqualStrings("commit", tc.get("mode").?.string);
    try expectEqual(@as(usize, 0), tc.get("input").?.object.count());
    try std.testing.expect(!(try h.replayRecord(cm)).?.envelope.get("replayable").?.bool);
    try expectEqualStrings("insert", tc.get("effects").?.array.items[0].object.get("kind").?.string);
    const refused = try h.call("counter.bump", .{ .id = id }, .{});
    try expectEqual(@as(u16, 428), refused.status);
    const tr = (try h.trace(refused)).?.envelope;
    try expectEqualStrings("idempotency_key_required", tr.get("decision").?.object.get("code").?.string);
    try std.testing.expect(!(try h.replayRecord(refused)).?.envelope.get("replayable").?.bool);

    // An idempotent replay answers under its own trace id, traced as replayed.
    const again = try h.call("counter.bump", .{ .id = id }, .{ .key = "b1" });
    try std.testing.expect(again.replayed);
    try std.testing.expect(!std.mem.eql(u8, b.envelope.get("trace").?.string, again.envelope.get("trace").?.string));
    const ta = (try h.trace(again)).?.envelope;
    try expectEqualStrings("replayed", ta.get("decision").?.object.get("outcome").?.string);
    try expectEqual(@as(usize, 0), ta.get("effects").?.array.items.len);

    const unknown = try h.get("/_agent/trace/tr_0000000000000000");
    try expectEqual(@as(u16, 404), unknown.status);
    try expectEqualStrings("trace_not_found", unknown.errorCode().?);
}

test "traces replay to the same decision; a changed handler diverges" {
    var h = try testing.Harness(counter_ops).init(std.testing.allocator);
    defer h.deinit();
    const c = try h.call("counter.create", .{}, .{ .key = "k1" });
    const id = c.data().?.object.get("id").?.string;
    _ = try h.call("counter.bump", .{ .id = id }, .{ .key = "b1" });
    const b = try h.call("counter.bump", .{ .id = id }, .{ .key = "b2" });
    const missing = try h.call("counter.bump", .{ .id = "ctr_nope" }, .{ .key = "b3" });
    const bad = try h.callRaw("counter.bump", "{\"id\":", .{ .key = "b4" });
    const planned = try h.call("counter.create", .{}, .{ .mode = .plan, .key = "k2" });
    const unkeyed = try h.call("counter.get", .{ .id = id }, .{});

    // Each replays on a fresh harness: nothing but the trace carries state over.
    for ([_]testing.Reply{ c, b, missing, bad, planned, unkeyed }) |r| {
        const t = (try h.replayRecord(r)).?;
        var fresh = try testing.Harness(counter_ops).init(std.testing.allocator);
        defer fresh.deinit();
        try fresh.replayTrace(t.body);
    }

    // The bump trace read n = 1 and decided n = 2. A handler that adds two instead
    // decides differently from the same reads.
    const Bump2 = struct {
        fn bump(ctx: *Ctx, in: counter_app.Bump.Input) counter_app.Bump.Result {
            var x = (try ctx.read(counter_app.Counter, in.id)) orelse return error.CounterNotFound;
            x.n += 2;
            ctx.update(counter_app.Counter, in.id, x) catch return error.CounterNotFound;
            return .{ .n = x.n };
        }
    };
    const changed_ops = .{ .{ counter_app.Create, counter_app.create }, .{ counter_app.Bump, Bump2.bump } };
    const changed_table = comptime routes(changed_ops);
    var sim: host.Sim = .init(0);
    const r = try host.replay(sim.io(), &changed_table, h.arena(), (try h.replayRecord(b)).?.body);
    try std.testing.expect(!r.same);
    try expectEqualStrings("{\"status\":200,\"ok\":true,\"data\":{\"n\":2}}", r.recorded);
    try expectEqualStrings("{\"status\":200,\"ok\":true,\"data\":{\"n\":3}}", r.replayed);

    // Commits are recorded but not replayable.
    const cm = try h.commit("counter.create", planned, "k2");
    try std.testing.expectError(error.NotReplayable, h.replayTrace((try h.replayRecord(cm)).?.body));
}

const reminder_app = struct {
    const Reminder = struct {
        pub const table = "reminders";
        pub const id_prefix = "rem";
        pub const indexes = .{.{ .sent, .due_ns }};
        id: []const u8 = "",
        due_ns: i64,
        sent: bool = false,
    };
    const Create = op(.{
        .name = "reminder.create",
        .doc = "Remind at a time.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct { due_ns: i64 },
        .Output = struct { id: []const u8 },
        .Errors = error{},
    });
    const Send = op(.{
        .name = "reminder.send",
        .doc = "Send the reminders that are due.",
        .effects = &.{ .read, .write, .external },
        .idempotency = .key_required,
        .every_ms = 1000,
        .Input = struct { limit: u32 = 2 },
        .Output = struct { sent: usize },
        .Errors = error{},
    });
    const Mail = external(.{
        .name = "mail.send",
        .doc = "Send a mail.",
        .Request = MailRequest,
        .Response = MailResponse,
        .planned = plannedMail,
    });
    const MailRequest = struct { id: []const u8 };
    const MailResponse = struct { ok: bool };
    fn plannedMail(_: MailRequest) MailResponse {
        return .{ .ok = true };
    }
    fn create(ctx: *Ctx, in: Create.Input) Create.Result {
        return .{ .id = try ctx.insert(Reminder, .{ .due_ns = in.due_ns }) };
    }
    fn send(ctx: *Ctx, in: Send.Input) Send.Result {
        const due = try ctx.query(Reminder, .{ .where = .{ .sent = false, .due_ns = .{ .lte = ctx.now() } }, .order_by = .due_ns, .limit = in.limit });
        for (due.items) |d| {
            _ = try ctx.external(Mail, .{ .id = d.id });
            ctx.update(Reminder, d.id, .{ .due_ns = d.due_ns, .sent = true }) catch return error.StoreFailed;
        }
        return .{ .sent = due.items.len };
    }
    const ops = .{ .{ Create, create }, .{ Send, send } };

    var down = false;
    fn mail(_: Mail.Request) anyerror!Mail.Response {
        if (down) return error.ConnectionRefused;
        return .{ .ok = true };
    }
};

test "scheduled ops: called by the server once per interval, and by nobody else" {
    var h = try testing.Harness(reminder_app.ops).init(std.testing.allocator);
    defer h.deinit();
    reminder_app.down = false;
    try h.stub(reminder_app.Mail, reminder_app.mail);

    // No client can call it, and no document speaks of it.
    try expectEqualStrings("unknown_op", (try h.call("reminder.send", .{}, .{ .key = "k" })).errorCode().?);
    try std.testing.expect(std.mem.indexOf(u8, comptime contract.contractDoc(reminder_app.ops), "reminder.send") == null);

    // Nothing due: nothing is left behind.
    const before = try h.store.recordCount();
    try std.testing.expectEqual(@as(usize, 0), try h.runSchedules());
    try std.testing.expectEqual(before, try h.store.recordCount());
    try std.testing.expect(try h.store.recall(h.arena(), "reminder.send", "schedule:reminder.send:0") == null);

    const now: i64 = @intCast(std.Io.Clock.real.now(h.io()).nanoseconds);
    for ([_][]const u8{ "a", "b", "c" }) |k| _ = try h.call("reminder.create", .{ .due_ns = now + 500 * std.time.ns_per_ms }, .{ .key = k });
    // The interval has had its call.
    try std.testing.expectEqual(@as(usize, 0), try h.runSchedules());
    h.advance(std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), try h.runSchedules());
    try std.testing.expectEqual(@as(usize, 2), h.external_calls.items.len);
    // Not twice in one interval, and not after a restart either: the key remembers.
    try std.testing.expectEqual(@as(usize, 0), try h.runSchedules());
    h.schedule = @splat(.{});
    try std.testing.expectEqual(@as(usize, 0), try h.runSchedules());
    try std.testing.expectEqual(@as(usize, 2), h.external_calls.items.len);

    // The service is down: again after 1 s, then 2 s, but the next interval comes first.
    reminder_app.down = true;
    defer reminder_app.down = false;
    h.advance(std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 0), try h.runSchedules());
    const tried = h.external_calls.items.len;
    try std.testing.expectEqual(@as(usize, 3), tried);
    try std.testing.expectEqual(@as(usize, 0), try h.runSchedules()); // not at once
    try std.testing.expectEqual(tried, h.external_calls.items.len);
    reminder_app.down = false;
    // Intervals in between are skipped: one call does what is due.
    h.advance(10 * std.time.ns_per_s);
    try std.testing.expectEqual(@as(usize, 1), try h.runSchedules());
    try std.testing.expectEqual(@as(usize, 4), h.external_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), try h.runSchedules());
}

const job_app = struct {
    const Sum = op(.{
        .name = "sum.run",
        .doc = "Add the numbers 1 to n, in the background.",
        .effects = &.{.read},
        .job = true,
        .Input = struct { n: i64 },
        .Output = struct { n: i64, total: i64 },
        .Errors = error{TooBig},
    });

    fn sum(_: *Ctx, in: Sum.Input) Sum.Result {
        if (in.n > 1000) return error.TooBig;
        var total: i64 = 0;
        var i: i64 = 1;
        while (i <= in.n) : (i += 1) total += i;
        return .{ .n = in.n, .total = total };
    }

    const ops = .{.{ Sum, sum }};
};

test "jobs: a .job op answers 202 job_started and its job holds the result" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const d = (try expectJson(arena, comptime contract.descriptor(job_app.Sum))).object;
    try std.testing.expect(d.get("job").?.bool);
    try std.testing.expect(std.mem.indexOf(u8, comptime contract.llmsLine(job_app.Sum), "job_started") != null);
    try std.testing.expect((try expectJson(arena, comptime contract.descriptor(test_app.Greet))).object.get("job") == null);

    var h = try testing.Harness(job_app.ops).init(std.testing.allocator);
    defer h.deinit();
    const started = try h.call("sum.run", .{ .n = 4 }, .{ .key = "s1" });
    try std.testing.expectEqual(@as(u16, 202), started.status);
    try expectEqualStrings("job_started", started.errorCode().?);
    try expectEqualStrings("queued", (try h.job(started)).envelope.get("status").?.string);

    const bad = try h.callRaw("sum.run", "{\"m\":1}", .{ .key = "s2" });
    try std.testing.expectEqual(@as(u16, 400), bad.status);
    const too_big = try h.call("sum.run", .{ .n = 5000 }, .{});
    try std.testing.expectEqual(@as(u16, 202), too_big.status);
    const plan = try h.call("sum.run", .{ .n = 3 }, .{ .mode = .plan });
    try std.testing.expectEqual(@as(i64, 6), plan.data().?.object.get("total").?.integer);

    try std.testing.expectEqual(@as(usize, 2), try h.runJobs());
    const done = try h.job(started);
    try expectEqualStrings("succeeded", done.envelope.get("status").?.string);
    try std.testing.expectEqual(@as(i64, 10), done.envelope.get("response").?.object.get("data").?.object.get("total").?.integer);
    const failed = (try h.job(too_big)).envelope;
    try expectEqualStrings("failed", failed.get("status").?.string);
    try expectEqualStrings("too_big", failed.get("response").?.object.get("error").?.object.get("code").?.string);

    const again = try h.call("sum.run", .{ .n = 4 }, .{ .key = "s1" });
    try std.testing.expectEqual(@as(u16, 200), again.status);
    try std.testing.expect(again.replayed);
}

const priced_app = struct {
    const Quote = op(.{
        .name = "quote.get",
        .doc = "Quote a price; costs 3 units.",
        .effects = &.{.read},
        .cost = 3,
        .Input = struct {},
        .Output = struct { price: i64 },
        .Errors = error{},
    });

    fn quote(_: *Ctx, _: Quote.Input) Quote.Result {
        return .{ .price = 42 };
    }

    const ops = .{.{ Quote, quote }};
};

test "budgets: a .cost op spends the caller's budget, then 429" {
    try std.testing.expect(std.mem.indexOf(u8, comptime contract.llmsLine(priced_app.Quote), "Costs 3 units") != null);
    var h = try testing.Harness(priced_app.ops).init(std.testing.allocator);
    defer h.deinit();
    h.cost_budget = .{ .units = 7 };
    h.caller = "10.0.0.9";
    for ([_]i64{ 4, 1 }) |left| {
        const r = try h.call("quote.get", .{}, .{});
        try std.testing.expectEqual(@as(u16, 200), r.status);
        const cost = r.envelope.get("cost").?.object;
        try std.testing.expectEqual(@as(i64, 3), cost.get("units").?.integer);
        try std.testing.expectEqual(left, cost.get("remaining").?.integer);
    }
    const over = try h.call("quote.get", .{}, .{});
    try std.testing.expectEqual(@as(u16, 429), over.status);
    try expectEqualStrings("budget_exceeded", over.errorCode().?);
    try std.testing.expectEqual(@as(i64, 3600), over.envelope.get("error").?.object.get("retry_after").?.integer);
    h.advance(std.time.ns_per_hour);
    try std.testing.expectEqual(@as(u16, 200), (try h.call("quote.get", .{}, .{})).status);
}

const ext_app = struct {
    const ChargeRequest = struct { amount: i64 };
    const ChargeResponse = struct { charge_id: []const u8 };
    const Charge = external(.{
        .name = "payments.charge",
        .doc = "Charge a card; returns the charge id.",
        .Request = ChargeRequest,
        .Response = ChargeResponse,
        .planned = struct {
            fn f(_: ChargeRequest) ChargeResponse {
                return .{ .charge_id = "ch_planned" };
            }
        }.f,
    });

    const Payment = struct { id: []const u8 = "", charge_id: []const u8, amount: i64 };

    const Pay = op(.{
        .name = "order.pay",
        .doc = "Charge an amount and record the payment.",
        .effects = &.{ .write, .external },
        .idempotency = .key_required,
        .Input = struct { amount: i64 },
        .Output = struct { payment_id: []const u8, charge_id: []const u8 },
        .Errors = error{},
    });

    fn pay(ctx: *Ctx, in: Pay.Input) Pay.Result {
        const charge = try ctx.external(Charge, .{ .amount = in.amount });
        const id = try ctx.insert(Payment, .{ .charge_id = charge.charge_id, .amount = in.amount });
        return .{ .payment_id = id, .charge_id = charge.charge_id };
    }

    const Sneaky = op(.{
        .name = "order.sneaky",
        .doc = "Calls out without declaring .external.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct {},
        .Output = struct { charge_id: []const u8 },
        .Errors = error{},
    });

    fn sneaky(ctx: *Ctx, _: Sneaky.Input) Sneaky.Result {
        return .{ .charge_id = (try ctx.external(Charge, .{ .amount = 1 })).charge_id };
    }

    const ops = .{ .{ Pay, pay }, .{ Sneaky, sneaky } };

    fn fakeCharge(req: Charge.Request) anyerror!Charge.Response {
        return .{ .charge_id = if (req.amount > 0) "ch_real" else return error.Declined };
    }

    fn realCharge(_: std.Io, arena: std.mem.Allocator, key: []const u8, req: Charge.Request) anyerror!Charge.Response {
        return .{ .charge_id = try std.fmt.allocPrint(arena, "ch_{d}_{s}", .{ req.amount, key[0..8] }) };
    }
};

test "external: ctx.external calls the service live, pretends in a plan, replays from the trace" {
    var h = try testing.Harness(ext_app.ops).init(std.testing.allocator);
    defer h.deinit();

    const unstubbed = try h.call("order.pay", .{ .amount = 5 }, .{ .key = "a" });
    try std.testing.expectEqual(@as(u16, 500), unstubbed.status);
    try std.testing.expectEqual(@as(usize, 0), try h.recordCount());

    try h.stub(ext_app.Charge, ext_app.fakeCharge);
    const paid = try h.call("order.pay", .{ .amount = 5 }, .{ .key = "b" });
    try std.testing.expectEqual(@as(u16, 200), paid.status);
    try expectEqualStrings("ch_real", paid.data().?.object.get("charge_id").?.string);
    try std.testing.expectEqual(@as(usize, 1), h.external_calls.items.len);
    try expectEqualStrings("{\"amount\":5}", h.external_calls.items[0].request);
    try std.testing.expect(std.mem.startsWith(u8, h.external_calls.items[0].key, "ext_"));

    // The trace replays from the recorded response, without calling the service.
    try h.replayTrace((try h.replayRecord(paid)).?.body);
    try std.testing.expectEqual(@as(usize, 1), h.external_calls.items.len);

    const plan = try h.call("order.pay", .{ .amount = 7 }, .{ .mode = .plan, .key = "c" });
    try expectEqualStrings("ch_planned", plan.data().?.object.get("charge_id").?.string);
    try std.testing.expectEqual(@as(usize, 1), h.external_calls.items.len);
    var kinds: [2][]const u8 = undefined;
    for (plan.plan().?.get("effects").?.array.items, &kinds) |e, *k| k.* = e.object.get("kind").?.string;
    try expectEqualStrings("insert", kinds[0]);
    try expectEqualStrings("external", kinds[1]);
    const committed = try h.commit("order.pay", plan, "c");
    try std.testing.expectEqual(@as(u16, 200), committed.status);
    try expectEqualStrings("ch_real", committed.data().?.object.get("charge_id").?.string);
    try std.testing.expectEqual(@as(usize, 2), h.external_calls.items.len);

    const declined = try h.call("order.pay", .{ .amount = 0 }, .{ .key = "d" });
    try std.testing.expectEqual(@as(u16, 500), declined.status);
    try std.testing.expect(declined.envelope.get("error").?.object.get("retryable").?.bool);

    const sneaky = try h.call("order.sneaky", .{}, .{ .key = "e" });
    try std.testing.expectEqual(@as(u16, 500), sneaky.status);
    try std.testing.expectEqual(@as(usize, 3), h.external_calls.items.len);
}

const money_app = struct {
    const RefundRequest = struct { amount: i64 };
    const RefundResponse = struct { refund_id: []const u8 };
    const Refund = external(.{
        .name = "payments.refund",
        .doc = "Refund an amount to a customer; returns the refund id.",
        .Request = RefundRequest,
        .Response = RefundResponse,
        .planned = struct {
            fn f(_: RefundRequest) RefundResponse {
                return .{ .refund_id = "rf_planned" };
            }
        }.f,
    });

    const RefundOp = op(.{
        .name = "order.refund",
        .doc = "Refund an amount.",
        .effects = &.{.money},
        .idempotency = .key_required,
        .Input = struct { amount: i64 },
        .Output = struct { refund_id: []const u8 },
        .Errors = error{},
    });

    fn refund(ctx: *Ctx, in: RefundOp.Input) RefundOp.Result {
        return .{ .refund_id = (try ctx.money(Refund, .{ .amount = in.amount })).refund_id };
    }

    const ops = .{.{ RefundOp, refund }};

    fn fakeRefund(_: Refund.Request) anyerror!Refund.Response {
        return .{ .refund_id = "rf_real" };
    }
};

test "money: ctx.money waits for approval, then moves money as a money effect" {
    var h = try testing.Harness(money_app.ops).init(std.testing.allocator);
    defer h.deinit();
    try h.stub(money_app.Refund, money_app.fakeRefund);

    const plan = try h.call("order.refund", .{ .amount = 5 }, .{ .mode = .plan, .key = "p" });
    try expectEqualStrings("rf_planned", plan.data().?.object.get("refund_id").?.string);
    try expectEqualStrings("money", plan.plan().?.get("effects").?.array.items[0].object.get("kind").?.string);
    try std.testing.expectEqual(@as(usize, 0), h.external_calls.items.len);

    const waiting = try h.call("order.refund", .{ .amount = 5 }, .{ .key = "r" });
    try std.testing.expectEqual(@as(u16, 202), waiting.status);
    try std.testing.expectEqual(@as(usize, 0), h.external_calls.items.len);
    _ = try h.approve(waiting);
    const done = try h.call("order.refund", .{ .amount = 5 }, .{ .key = "r" });
    try std.testing.expectEqual(@as(u16, 200), done.status);
    try expectEqualStrings("rf_real", done.data().?.object.get("refund_id").?.string);
    try std.testing.expectEqual(@as(usize, 1), h.external_calls.items.len);
}

test "external: bf.externals dispatches by service name" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const ext = externals(.{.{ ext_app.Charge, ext_app.realCharge }});
    const req: host.ExternalRequest = .{ .io = std.testing.io, .arena = arena, .service = "payments.charge", .request = "{\"amount\":3}", .key = "ext_0123456789" };
    try expectEqualStrings("{\"charge_id\":\"ch_3_ext_0123\"}", try ext.call(ext.ctx, req));
    var other = req;
    other.service = "mail.send";
    // The unknown service logs a warning by design; keep it out of the test output.
    const level = std.testing.log_level;
    std.testing.log_level = .err;
    defer std.testing.log_level = level;
    try std.testing.expectError(error.UnknownService, ext.call(ext.ctx, other));
}

const accounts = struct {
    const Account = struct {
        pub const table = "accounts";
        id: []const u8 = "",
        name: []const u8,
        doc: Json = .{ .value = .null },
        home: ?[]const u8 = null,
    };
    const Register = op(.{
        .name = "account.register",
        .doc = "Make an account under a chosen id and get its bearer token.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct { id: []const u8, name: []const u8 },
        .Output = struct { token: []const u8 },
        .Errors = error{Taken},
        .http = .{ .method = .POST, .path = "/accounts", .status = 201, .errors = .{ .Taken = 409 } },
    });
    fn register(ctx: *Ctx, in: Register.Input) Register.Result {
        ctx.insertAs(Account, in.id, .{ .name = in.name }) catch |err| return switch (err) {
            error.Conflict => ctx.fail(error.Taken, "that id is in use"),
            else => |e| e,
        };
        try ctx.notify(null, .{ .type = "joined" });
        return .{ .token = try ctx.issueCredential(in.id) };
    }
    const Me = op(.{
        .name = "account.me",
        .doc = "Read the caller's account.",
        .effects = &.{.read},
        .auth = .required,
        .context = .{ .request = true },
        .Input = struct {},
        .Output = struct { id: []const u8, name: []const u8, country: ?[]const u8, doc: Json, home: ?[]const u8 },
        .Errors = error{},
        .http = .{ .method = .GET, .path = "/me" },
    });
    fn me(ctx: *Ctx, _: Me.Input) Me.Result {
        const a = (try ctx.read(Account, ctx.caller().?)).?;
        return .{ .id = a.id, .name = a.name, .country = ctx.request().header("x-country"), .doc = a.doc, .home = a.home };
    }
    const Save = op(.{
        .name = "account.save",
        .doc = "Store the caller's document as it is; home: null clears it, absent keeps it.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .auth = .required,
        .Input = struct { doc: Json, home: Maybe([]const u8) = .absent },
        .Output = struct { names: usize },
        .Errors = error{},
        .http = .{ .method = .PUT, .path = "/me/doc", .body = .{ .value = "doc" }, .idempotency = .optional },
    });
    fn save(ctx: *Ctx, in: Save.Input) Save.Result {
        const id = ctx.caller().?;
        var a = (try ctx.read(Account, id)).?;
        a.doc = in.doc;
        switch (in.home) {
            .absent => {},
            .null => a.home = null,
            .value => |h| a.home = h,
        }
        ctx.update(Account, id, a) catch |err| return switch (err) {
            error.NotFound => error.StoreFailed,
            else => |e| e,
        };
        return .{ .names = (try ctx.find(Account, "name", a.name, 10)).len };
    }
    const ops = .{ .{ Register, register }, .{ Me, me }, .{ Save, save } };
};

const query_test = struct {
    const State = enum { open, done };
    const Todo = struct {
        pub const table = "task";
        pub const indexes = .{ .{ .owner, .state, .due }, .{.due} };
        id: []const u8 = "",
        owner: []const u8,
        state: State = .open,
        due: ?i64 = null,
    };
    const Add = op(.{
        .name = "task.add",
        .doc = "Add a task.",
        .effects = &.{.write},
        .idempotency = .key_required,
        .Input = struct { owner: []const u8, state: State = .open, due: ?i64 = null },
        .Output = struct { task_id: []const u8 },
        .Errors = error{},
    });
    fn add(ctx: *Ctx, in: Add.Input) Add.Result {
        return .{ .task_id = try ctx.insert(Todo, .{ .owner = in.owner, .state = in.state, .due = in.due }) };
    }
    const List = op(.{
        .name = "task.list",
        .doc = "List tasks, the latest due first.",
        .effects = &.{.read},
        .Input = struct { owner: ?[]const u8 = null, before: ?i64 = null, cursor: ?[]const u8 = null, limit: u32 = 2 },
        .Output = struct { due: []const ?i64, next_cursor: ?[]const u8 },
        .Errors = error{},
    });
    fn list(ctx: *Ctx, in: List.Input) List.Result {
        const page = if (in.before) |t|
            try ctx.query(Todo, .{ .where = .{ .owner = given(in.owner), .due = .{ .gte = 1, .lt = t } }, .order_by = .due, .limit = in.limit })
        else
            try ctx.query(Todo, .{ .where = .{ .owner = given(in.owner), .state = .open }, .order_by = .due, .desc = true, .after = in.cursor, .limit = in.limit });
        const due = try ctx.arena.alloc(?i64, page.items.len);
        for (page.items, due) |t, *d| d.* = t.due;
        return .{ .due = due, .next_cursor = page.next };
    }
    const ops = .{ .{ Add, add }, .{ List, list } };
};

test "query: filters, order, cursors, optional filters, replay" {
    var h = try testing.Harness(query_test.ops).init(std.testing.allocator);
    defer h.deinit();
    for ([_]struct { []const u8, query_test.State, ?i64 }{
        .{ "ann", .open, 5 }, .{ "ann", .open, 9 }, .{ "ann", .open, null }, .{ "ann", .done, 7 },
        .{ "bob", .open, 6 }, .{ "ann", .open, 5 },
    }, 0..) |t, i| {
        const key = try std.fmt.allocPrint(h.arena(), "k{d}", .{i});
        try expectEqual(@as(u16, 200), (try h.call("task.add", .{ .owner = t[0], .state = t[1], .due = t[2] }, .{ .key = key })).status);
    }
    const dues = struct {
        fn f(r: anytype, want: []const ?i64) !void {
            const got = r.envelope.get("data").?.object.get("due").?.array.items;
            try expectEqual(want.len, got.len);
            for (want, got) |w, g| try expectEqual(w, if (g == .null) null else g.integer);
        }
    }.f;
    // The answers are the same before and after the indexes are built.
    for (0..2) |_| {
        const first = try h.call("task.list", .{ .owner = "ann" }, .{});
        try dues(first, &.{ 9, 5 });
        const cursor = first.envelope.get("next_cursor").?.string;
        const second = try h.call("task.list", .{ .owner = "ann", .cursor = cursor }, .{});
        try dues(second, &.{ 5, null });
        try std.testing.expect(second.envelope.get("next_cursor") == null);
        // Everyone's; the page's end is seen without reading past it.
        const all = try h.call("task.list", .{ .limit = 5 }, .{});
        try dues(all, &.{ 9, 6, 5, 5, null });
        try std.testing.expect(all.envelope.get("next_cursor") == null);
        try dues(try h.call("task.list", .{ .before = 7, .limit = 9 }, .{}), &.{ 5, 5, 6 });
        // A replay holds only what was read, and still knows there is a next page.
        try h.replayTrace((try h.replayRecord(first)).?.body);
        try h.replayTrace((try h.replayRecord(second)).?.body);
        const bad = try h.call("task.list", .{ .owner = "ann", .cursor = "nope" }, .{});
        try expectEqual(@as(u16, 400), bad.status);
        try expectEqualStrings("invalid_input", bad.errorCode().?);
        try expectEqualStrings("/cursor", bad.envelope.get("error").?.object.get("path").?.string);
        while (try h.store.buildIndexes(h.arena())) {}
    }
}

test "accounts: insertAs, fail, credentials, caller, request, Json, Maybe, find" {
    var h = try testing.Harness(accounts.ops).init(std.testing.allocator);
    defer h.deinit();
    h.context_headers = &.{"x-country"};
    const reg = try h.request(.POST, "/accounts", .{ .body = "{\"id\":\"ann\",\"name\":\"Ann\"}", .key = "k1" });
    try std.testing.expectEqual(@as(u16, 201), reg.status);
    const token = (try reg.json()).?.object.get("token").?.string;
    const again = try h.request(.POST, "/accounts", .{ .body = "{\"id\":\"ann\",\"name\":\"Bo\"}", .key = "k2" });
    try std.testing.expectEqual(@as(u16, 409), again.status);
    try std.testing.expect(std.mem.indexOf(u8, again.body, "\"error\":\"that id is in use\"") != null);

    try std.testing.expectEqual(@as(u16, 401), (try h.request(.GET, "/me", .{})).status);
    const me = try h.request(.GET, "/me", .{ .token = token, .headers = &.{.{ "x-country", "RO" }} });
    try std.testing.expectEqual(@as(u16, 200), me.status);
    try std.testing.expectEqualStrings("{\"id\":\"ann\",\"name\":\"Ann\",\"country\":\"RO\",\"doc\":null,\"home\":null}", me.body);

    const saved = try h.request(.PUT, "/me/doc?home=Cluj", .{ .token = token, .body = "[1,{\"a\":true}]" });
    try std.testing.expectEqual(@as(u16, 200), saved.status);
    try std.testing.expectEqualStrings("{\"names\":1}", saved.body);
    try std.testing.expect(std.mem.indexOf(u8, (try h.request(.GET, "/me", .{ .token = token })).body, "\"doc\":[1,{\"a\":true}],\"home\":\"Cluj\"") != null);
    // Absent keeps it; null clears it (at /op, where the member can be null).
    _ = try h.callRaw("account.save", "{\"doc\":2}", .{ .key = "s2", .token = token });
    try std.testing.expect(std.mem.indexOf(u8, (try h.request(.GET, "/me", .{ .token = token })).body, "\"home\":\"Cluj\"") != null);
    _ = try h.callRaw("account.save", "{\"doc\":2,\"home\":null}", .{ .key = "s3", .token = token });
    try std.testing.expect(std.mem.indexOf(u8, (try h.request(.GET, "/me", .{ .token = token })).body, "\"home\":null") != null);
    // A client may not claim to be someone.
    try std.testing.expectEqual(@as(u16, 400), (try h.callRaw("account.save", "{\"doc\":1,\"_caller\":\"bo\"}", .{ .key = "s4", .token = token })).status);
}

test "config.load: JSON file, then PREFIX_SECTION__KEY overrides" {
    const Cfg = struct {
        server: struct { port: u16 = 8080, host: []const u8 = "0.0.0.0" } = .{},
        ibkr: struct { tickers: []const []const u8 = &.{}, paper: bool = true } = .{},
    };
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "c.json", .data = "{\"server\":{\"port\":9000},\"ibkr\":{\"tickers\":[\"AAPL\"]}}" });
    var env: std.process.Environ.Map = .init(arena);
    try env.put("SEPTAR_IBKR__TICKERS", "SPY, QQQ");
    try env.put("SEPTAR_IBKR__PAPER", "false");
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "c.json", arena);
    const c = try config.load(Cfg, std.testing.io, arena, &env, path, "SEPTAR");
    try std.testing.expectEqual(@as(u16, 9000), c.server.port);
    try std.testing.expectEqualStrings("0.0.0.0", c.server.host);
    try std.testing.expectEqual(@as(usize, 2), c.ibkr.tickers.len);
    try std.testing.expectEqualStrings("QQQ", c.ibkr.tickers[1]);
    try std.testing.expect(!c.ibkr.paper);
}

const migration_test = struct {
    const V1 = struct {
        pub const table = "bill";
        id: []const u8,
        total: f64,
        note: []const u8 = "",
    };
    const Bill = struct { id: []const u8, total_cents: i64, note: ?[]const u8 = null };
    fn toCents(_: std.mem.Allocator, old: V1) !?Bill {
        if (old.total < 0) return null;
        if (old.total > 1e6) return error.TooMuch;
        return .{ .id = old.id, .total_cents = @round(old.total * 100), .note = if (old.note.len > 0) old.note else null };
    }
    const all = [_]host.migrate.Migration{migration("cents", V1, Bill, toCents)};
};

test "migration: old records become the new type, or are deleted; one that does not fit stops it" {
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try host.Store.open(":memory:");
    defer store.close();
    try store.put("bill", "a", "{\"id\":\"a\",\"total\":12.34,\"note\":\"x\",\"gone\":1}");
    try store.put("bill", "b", "{\"id\":\"b\",\"total\":-1}");
    try store.put("bill", "c", "{\"id\":\"c\"}");
    const r = try host.migrate.run(&store, std.testing.allocator, arena, &migration_test.all, 1, false);
    try std.testing.expect(std.mem.indexOf(u8, r.refused, "failed on bill \"c\": MissingField") != null);
    try store.put("bill", "c", "{\"id\":\"c\",\"total\":2}");
    const ok = try host.migrate.run(&store, std.testing.allocator, arena, &migration_test.all, 1, false);
    try std.testing.expectEqual(@as(usize, 1), ok.applied[0].deleted);
    var tx: host.Tx = .{ .store = &store, .arena = arena, .mode = .plan, .op = "", .id_seed = "" };
    const a = try decodeRecord(migration_test.Bill, arena, (try tx.get("bill", "a")).?);
    try std.testing.expectEqual(@as(i64, 1234), a.total_cents);
    try std.testing.expectEqualStrings("x", a.note.?);
}
