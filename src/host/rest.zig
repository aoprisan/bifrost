//! REST bindings: plain HTTP routes (`GET /invoices/{invoice_id}`) into the same
//! operations agents call at `POST /op/{name}` (docs/rest-bindings.md).
//!
//! A framework attaches a `Binding` to a `host.Route` (`Route.http`). This file holds
//! everything about bindings that does not depend on how ops are declared, so bifrost
//! (Zig, at comptime) and galdr (Roc, from the descriptor at startup) share it:
//! - `check` / `duplicate`: the binding rules, without allocating, so they also run at
//!   comptime and become compile errors in bifrost;
//! - `match`: which route a method and path select (or 405 and its `Allow`);
//! - `assemble`: the op's input JSON from path parameters, query and body;
//! - `respond`: the stored envelope turned into a plain REST response;
//! - `openapiPaths`: the OpenAPI path items of the bindings.
//! `App.handle` (root.zig) wires them together; the call itself is the same `runAs`.

const std = @import("std");
const host = @import("root.zig");

/// Methods a binding can use.
pub const Method = enum { GET, POST, PUT, PATCH, DELETE };

/// Whether a REST call of an op that needs an Idempotency-Key must send one.
pub const KeyMode = enum {
    /// 428 `idempotency_key_required` without one, as at `POST /op/{name}`.
    required,
    /// Without a key the call runs once under a key made from its trace id: derived ids
    /// stay unique, and a retry without a key is a new call. Not for gated ops.
    optional,
};

/// The JSON type of a top-level input member, which says how a path or query string
/// converts. `other` (objects, arrays) cannot travel in a path or query.
pub const Kind = enum { string, integer, number, boolean, other };

/// One top-level input member: its name and kind.
pub const Field = struct { name: []const u8, kind: Kind };

/// The HTTP status a REST call answers for a domain error (by its snake_case code)
/// instead of 422, e.g. `.{ .code = "invoice_not_found", .status = 404 }`.
pub const ErrorStatus = struct { code: []const u8, status: u16 };

/// A plain HTTP route into an op. Built by the framework; see `check` for the rules.
pub const Binding = struct {
    method: Method,
    /// Literal segments and `{field}` parameters, each a whole segment, e.g.
    /// `/invoices/{invoice_id}`. Each parameter names a scalar member of the input.
    path: []const u8,
    /// Success status: 200, 201, 202 or 204 (204 sends no body).
    status: u16 = 200,
    /// `Location` header template filled from top-level output members, e.g.
    /// `/invoices/{invoice_id}` (typically with 201).
    location: ?[]const u8 = null,
    /// Only matters when the op needs an Idempotency-Key.
    key: KeyMode = .required,
    /// Domain errors answered with a status other than 422 (typically 404 or 409).
    errors: []const ErrorStatus = &.{},
    /// The op's top-level input members: how path and query strings convert, and what
    /// the rules check parameters against.
    fields: []const Field = &.{},
    /// How the request body becomes input (`Body`); `.members` by default.
    body: Body = .members,
    /// The largest body this route takes, in bytes (413 `payload_too_large` past it);
    /// null: `ServeOptions.max_body`. A limit above it raises what the transport reads.
    max_body: ?usize = null,
};

/// How a REST request body becomes the op's input.
pub const Body = union(enum) {
    /// A JSON object whose members are input members (the default).
    members,
    /// Any JSON value, put whole into this input member (e.g. a document a client
    /// stores as it is: `PUT /garden` with the garden as the body).
    value: []const u8,
    /// The bytes as they are, base64 (standard alphabet, padded) into this string
    /// member, e.g. a photograph; `Content-Type` is not checked.
    raw: []const u8,

    /// The member a whole body goes into, or null for `.members`.
    pub fn member(b: Body) ?[]const u8 {
        return switch (b) {
            .members => null,
            .value, .raw => |m| m,
        };
    }
};

/// Query parameters the host keeps for itself on REST routes (`?mode=plan`,
/// `?fields=a,b`): never passed to an op.
pub const reserved_query = [_][]const u8{ "mode", "fields" };

/// First path segments that belong to the agent surface.
pub const reserved_prefixes = [_][]const u8{ "op", "_agent", "mcp", ".well-known", "openapi.json", "llms.txt" };

/// A broken binding rule: `rule` names it, `message` says what is wrong (a constant), and
/// `subject` is the parameter, field or error it is about (may be empty).
pub const Violation = struct { rule: []const u8, message: []const u8, subject: []const u8 = "" };

/// What the rules need to know about the op besides its binding.
pub const OpFacts = struct {
    /// The op declares no effect but `read`.
    read_only: bool,
    /// The op has `money` or `irreversible` effects (the approval gate).
    gated: bool = false,
    /// snake_case codes of the op's domain errors.
    error_codes: []const []const u8 = &.{},
    /// Top-level output members; null when the output is not an object.
    output_fields: ?[]const []const u8 = null,
};

/// The first rule `b` breaks, or null. Allocates nothing, so it runs at comptime too.
/// Rules: http-path-syntax, http-reserved-path, http-param-unknown-field,
/// http-param-type, http-get-read-only, http-body-method, http-reserved-field,
/// http-status, http-location-unknown-field, http-idempotency-gated,
/// http-error-unknown, http-error-status, http-body-unknown-field, http-body-raw-string.
/// (`duplicate` checks http-route-duplicate.)
pub fn check(b: Binding, facts: OpFacts) ?Violation {
    if (syntax(b.path)) |v| return v;
    var segs = segments(b.path);
    if (segs.next()) |first| for (reserved_prefixes) |p| {
        if (std.mem.eql(u8, first, p)) return .{ .rule = "http-reserved-path", .message = "the path is under a prefix the agent surface uses (/op, /_agent, /mcp, /.well-known, /openapi.json, /llms.txt)", .subject = b.path };
    };
    segs = segments(b.path);
    while (segs.next()) |s| {
        const name = param(s) orelse continue;
        const f = field(b.fields, name) orelse return .{ .rule = "http-param-unknown-field", .message = "a path parameter is not a member of the input", .subject = name };
        if (f.kind == .other) return .{ .rule = "http-param-type", .message = "a path parameter must be a string, integer, number, boolean or enum member", .subject = name };
    }
    if (b.method == .GET and !facts.read_only)
        return .{ .rule = "http-get-read-only", .message = "GET is for ops whose only effect is read", .subject = b.path };
    if (b.method == .GET or b.method == .DELETE) {
        for (b.fields) |f| {
            if (isParam(b.path, f.name)) continue;
            if (f.kind == .other) return .{ .rule = "http-body-method", .message = "GET and DELETE take no body, and this input member is an object or array, so it cannot travel in the query", .subject = f.name };
            for (reserved_query) |q| if (std.mem.eql(u8, q, f.name))
                return .{ .rule = "http-reserved-field", .message = "this input member would be a query parameter, but the host keeps it (?mode, ?fields)", .subject = f.name };
        }
    }
    switch (b.status) {
        200, 201, 202, 204 => {},
        else => return .{ .rule = "http-status", .message = "the success status must be 200, 201, 202 or 204", .subject = "" },
    }
    if (b.location) |loc| {
        if (syntax(loc)) |v| return .{ .rule = "http-location-unknown-field", .message = "the location template is not a path", .subject = v.subject };
        var it = segments(loc);
        while (it.next()) |s| {
            const name = param(s) orelse continue;
            const outs = facts.output_fields orelse return .{ .rule = "http-location-unknown-field", .message = "a location parameter needs an object output", .subject = name };
            for (outs) |o| {
                if (std.mem.eql(u8, o, name)) break;
            } else return .{ .rule = "http-location-unknown-field", .message = "a location parameter is not a member of the output", .subject = name };
        }
    }
    if (b.body.member()) |m| {
        if (b.method == .GET or b.method == .DELETE) return .{ .rule = "http-body-method", .message = "GET and DELETE take no body, so the body cannot go into an input member", .subject = m };
        const f = field(b.fields, m) orelse return .{ .rule = "http-body-unknown-field", .message = "the body's member is not a member of the input", .subject = m };
        if (isParam(b.path, m)) return .{ .rule = "http-body-unknown-field", .message = "the body's member is also a path parameter", .subject = m };
        if (b.body == .raw and f.kind != .string) return .{ .rule = "http-body-raw-string", .message = "a raw body goes into a string member (base64)", .subject = m };
    }
    if (b.key == .optional and facts.gated)
        return .{ .rule = "http-idempotency-gated", .message = "an op with money or irreversible effects always needs an Idempotency-Key", .subject = "" };
    for (b.errors) |e| {
        for (facts.error_codes) |c| {
            if (std.mem.eql(u8, c, e.code)) break;
        } else return .{ .rule = "http-error-unknown", .message = "an error status names an error the op does not declare", .subject = e.code };
        if (e.status < 400 or e.status > 599) return .{ .rule = "http-error-status", .message = "an error status must be from 400 to 599", .subject = e.code };
    }
    return null;
}

/// Path syntax: starts with `/`, no empty segment, no `?`, `#` or `%`, and each
/// `{name}` is a whole segment with a name, used once.
fn syntax(path: []const u8) ?Violation {
    const bad: Violation = .{ .rule = "http-path-syntax", .message = "a path starts with /, has no empty segment, ?, # or %, and each {param} is a whole segment used once", .subject = path };
    if (path.len < 2 or path[0] != '/') return bad;
    if (std.mem.indexOfAny(u8, path, "?#% ") != null) return bad;
    var it = segments(path);
    var i: usize = 0;
    while (it.next()) |s| : (i += 1) {
        if (s.len == 0) return bad;
        const braces = std.mem.count(u8, s, "{") + std.mem.count(u8, s, "}");
        if (param(s)) |name| {
            if (name.len == 0 or braces != 2) return bad;
            var again = segments(path);
            var j: usize = 0;
            while (again.next()) |t| : (j += 1) {
                if (j != i) if (param(t)) |other| if (std.mem.eql(u8, other, name)) return bad;
            }
        } else if (braces != 0) return bad;
    }
    return null;
}

fn segments(path: []const u8) std.mem.SplitIterator(u8, .scalar) {
    return std.mem.splitScalar(u8, if (path.len > 0 and path[0] == '/') path[1..] else path, '/');
}

/// `name` for a `{name}` segment, else null.
fn param(seg: []const u8) ?[]const u8 {
    if (seg.len >= 2 and seg[0] == '{' and seg[seg.len - 1] == '}') return seg[1 .. seg.len - 1];
    return null;
}

fn isParam(path: []const u8, name: []const u8) bool {
    var it = segments(path);
    while (it.next()) |s| if (param(s)) |p| if (std.mem.eql(u8, p, name)) return true;
    return false;
}

fn field(fields: []const Field, name: []const u8) ?Field {
    for (fields) |f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// Two bindings with the same method and path shape (`/invoices/{a}` and
/// `/invoices/{b}` are one shape): the indexes of the first such pair of routes, or
/// null. Rule http-route-duplicate. Allocates nothing.
pub fn duplicate(routes: []const host.Route) ?[2]usize {
    for (routes, 0..) |a, i| {
        const ba = a.http orelse continue;
        for (routes[0..i], 0..) |b, j| {
            const bb = b.http orelse continue;
            if (ba.method == bb.method and sameShape(ba.path, bb.path)) return .{ j, i };
        }
    }
    return null;
}

fn sameShape(a: []const u8, b: []const u8) bool {
    var ia = segments(a);
    var ib = segments(b);
    while (true) {
        const sa = ia.next();
        const sb = ib.next();
        if (sa == null or sb == null) return sa == null and sb == null;
        const pa = param(sa.?) != null;
        const pb = param(sb.?) != null;
        if (pa != pb) return false;
        if (!pa and !std.mem.eql(u8, sa.?, sb.?)) return false;
    }
}

/// A path parameter's name and its percent-decoded value.
pub const Arg = struct { name: []const u8, value: []const u8 };

/// What `match` found for a request.
pub const Matched = union(enum) {
    /// No binding has this path.
    none,
    /// Bindings have this path, with other methods: the `Allow` header value.
    wrong_method: []const u8,
    found: struct { route: host.Route, args: []const Arg },
};

/// The route bound to `method` and `path`. When several shapes fit, the one with the
/// most literal segments wins (`/invoices/search` before `/invoices/{id}`).
pub fn match(arena: std.mem.Allocator, routes: []const host.Route, method: host.Request.Method, path: []const u8) !Matched {
    var best: ?host.Route = null;
    var best_literals: usize = 0;
    var allow: std.EnumSet(Method) = .empty;
    for (routes) |r| {
        const b = r.http orelse continue;
        const literals = fits(b.path, path) orelse continue;
        if (!sameMethod(b.method, method)) {
            allow.insert(b.method);
            continue;
        }
        if (best == null or literals > best_literals) {
            best = r;
            best_literals = literals;
        }
    }
    if (best) |r| {
        var args: std.ArrayList(Arg) = .empty;
        var it = segments(r.http.?.path);
        var got = segments(path);
        while (it.next()) |s| {
            const v = got.next().?;
            const name = param(s) orelse continue;
            const value = try arena.dupe(u8, v);
            try args.append(arena, .{ .name = name, .value = std.Uri.percentDecodeInPlace(value) });
        }
        return .{ .found = .{ .route = r, .args = args.items } };
    }
    if (allow.count() == 0) return .none;
    var aw: std.Io.Writer.Allocating = .init(arena);
    var it = allow.iterator();
    var first = true;
    while (it.next()) |m| {
        if (!first) try aw.writer.writeAll(", ");
        first = false;
        try aw.writer.writeAll(@tagName(m));
    }
    if (allow.contains(.GET)) try aw.writer.writeAll(", HEAD");
    return .{ .wrong_method = aw.written() };
}

fn sameMethod(m: Method, r: host.Request.Method) bool {
    return switch (r) {
        .GET => m == .GET,
        .POST => m == .POST,
        .PUT => m == .PUT,
        .PATCH => m == .PATCH,
        .DELETE => m == .DELETE,
        else => false,
    };
}

/// The number of literal segments when `template` fits `path`, else null.
fn fits(template: []const u8, path: []const u8) ?usize {
    var it = segments(template);
    var got = segments(path);
    var literals: usize = 0;
    while (true) {
        const t = it.next();
        const g = got.next();
        if (t == null or g == null) return if (t == null and g == null) literals else null;
        if (g.?.len == 0) return null;
        if (param(t.?) == null) {
            if (!std.mem.eql(u8, t.?, g.?)) return null;
            literals += 1;
        }
    }
}

/// The op's input, or the problem with it.
pub const Assembled = union(enum) { ok: []const u8, err: host.Problem };

/// The op's input JSON object: path parameters, then query parameters (except the
/// host's own, `reserved_query`), then the members of the JSON body. Path and query
/// strings convert by the member's `Kind`; a member given twice with different values,
/// a value that does not convert, a body that is not a JSON object, or a body on GET or
/// DELETE is 400 `invalid_input` with the member's pointer. Unknown members pass
/// through, so the op's decoder rejects them as it does at `/op`.
pub fn assemble(arena: std.mem.Allocator, b: Binding, args: []const Arg, query: []const u8, body: []const u8) !Assembled {
    var obj: std.json.ObjectMap = .empty;
    for (args) |a| {
        const v = convert(arena, b, a.name, a.value) catch |e| return .{ .err = try badValue(arena, a.name, e) };
        try obj.put(arena, a.name, v);
    }
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, pair, '=');
        const name = try decodeQuery(arena, pair[0 .. eq orelse pair.len]);
        const raw = try decodeQuery(arena, if (eq) |i| pair[i + 1 ..] else "");
        if (name.len == 0) continue;
        if (isReserved(name)) continue;
        const v = convert(arena, b, name, raw) catch |e| return .{ .err = try badValue(arena, name, e) };
        if (try conflicts(arena, &obj, name, v)) |p| return .{ .err = p };
    }
    if (b.max_body) |limit| if (body.len > limit) return .{ .err = try tooLarge(arena, limit) };
    switch (b.body) {
        .members => {},
        .raw => |m| {
            const enc = std.base64.standard.Encoder;
            if (obj.count() == 0) {
                // An upload is big, and base64 has nothing to escape: write it once.
                const head = try std.fmt.allocPrint(arena, "{{{f}:\"", .{std.json.fmt(m, .{})});
                const len = head.len + enc.calcSize(body.len);
                const text = try arena.alloc(u8, len + 2);
                @memcpy(text[0..head.len], head);
                _ = enc.encode(text[head.len..len], body);
                @memcpy(text[len..], "\"}");
                return .{ .ok = text };
            }
            const out = try arena.alloc(u8, enc.calcSize(body.len));
            if (try conflicts(arena, &obj, m, .{ .string = enc.encode(out, body) })) |p| return .{ .err = p };
            return .{ .ok = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = obj }, .{}) };
        },
        .value => |m| {
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena, body, .{}) catch {
                var p = host.Problem.framework(400, "invalid_input", "The body is not valid JSON");
                p.path = try pointer(arena, m);
                return .{ .err = p };
            };
            if (try conflicts(arena, &obj, m, v)) |p| return .{ .err = p };
            return .{ .ok = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = obj }, .{}) };
        },
    }
    const trimmed = std.mem.trim(u8, body, " \t\r\n");
    if (trimmed.len > 0) {
        if (b.method == .GET or b.method == .DELETE) {
            var p = host.Problem.framework(400, "invalid_input", "This route takes no body");
            p.detail = try std.fmt.allocPrint(arena, "{s} sends its input in the path and query", .{@tagName(b.method)});
            p.path = "";
            return .{ .err = p };
        }
        const v = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch {
            var p = host.Problem.framework(400, "invalid_input", "The body is not valid JSON");
            p.detail = "send a JSON object with the members the path and query do not carry";
            p.path = "";
            return .{ .err = p };
        };
        if (v != .object) {
            var p = host.Problem.framework(400, "invalid_input", "The body must be a JSON object");
            p.path = "";
            return .{ .err = p };
        }
        var members = v.object.iterator();
        while (members.next()) |m| if (try conflicts(arena, &obj, m.key_ptr.*, m.value_ptr.*)) |p| return .{ .err = p };
    }
    return .{ .ok = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = obj }, .{}) };
}

/// 413 `payload_too_large`: the body is over `limit` bytes.
pub fn tooLarge(arena: std.mem.Allocator, limit: usize) !host.Problem {
    var p = host.Problem.framework(413, "payload_too_large", "The body is too large");
    p.detail = try std.fmt.allocPrint(arena, "send at most {d} bytes", .{limit});
    return p;
}

fn isReserved(name: []const u8) bool {
    for (reserved_query) |q| if (std.mem.eql(u8, q, name)) return true;
    return false;
}

/// A query string's name or value, decoded (`+` is a space).
pub fn percentDecode(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    return decodeQuery(arena, s);
}

fn decodeQuery(arena: std.mem.Allocator, s: []const u8) ![]const u8 {
    const out = try arena.dupe(u8, s);
    for (out) |*c| if (c.* == '+') {
        c.* = ' ';
    };
    return std.Uri.percentDecodeInPlace(out);
}

/// Puts `name: v` into `obj`; a problem when it is already there with another value.
fn conflicts(arena: std.mem.Allocator, obj: *std.json.ObjectMap, name: []const u8, v: std.json.Value) !?host.Problem {
    if (obj.get(name)) |old| {
        const a = try std.json.Stringify.valueAlloc(arena, old, .{});
        const c = try std.json.Stringify.valueAlloc(arena, v, .{});
        if (std.mem.eql(u8, a, c)) return null;
        var p = host.Problem.framework(400, "invalid_input", "A member is given twice with different values");
        p.path = try pointer(arena, name);
        p.detail = try std.fmt.allocPrint(arena, "\"{s}\" comes from more than one of the path, the query and the body; send it once", .{name});
        return p;
    }
    try obj.put(arena, name, v);
    return null;
}

const ConvertError = error{ NotInteger, NotNumber, NotBoolean, NotScalar };

fn convert(arena: std.mem.Allocator, b: Binding, name: []const u8, raw: []const u8) ConvertError!std.json.Value {
    const kind: Kind = if (field(b.fields, name)) |f| f.kind else .string;
    _ = arena;
    return switch (kind) {
        .string => .{ .string = raw },
        .integer => .{ .integer = std.fmt.parseInt(i64, raw, 10) catch return error.NotInteger },
        .number => blk: {
            _ = std.fmt.parseFloat(f64, raw) catch return error.NotNumber;
            if (raw.len == 0 or std.mem.indexOfAny(u8, raw, "nNiI") != null) return error.NotNumber;
            break :blk .{ .number_string = raw };
        },
        .boolean => if (std.mem.eql(u8, raw, "true")) .{ .bool = true } else if (std.mem.eql(u8, raw, "false")) .{ .bool = false } else error.NotBoolean,
        .other => error.NotScalar,
    };
}

fn badValue(arena: std.mem.Allocator, name: []const u8, e: ConvertError) !host.Problem {
    var p = host.Problem.framework(400, "invalid_input", "A path or query value has the wrong type");
    p.path = try pointer(arena, name);
    p.detail = switch (e) {
        error.NotInteger => "must be an integer",
        error.NotNumber => "must be a number",
        error.NotBoolean => "must be true or false",
        error.NotScalar => "is an object or array; send it in a JSON body",
    };
    return p;
}

/// JSON Pointer of a top-level member.
fn pointer(arena: std.mem.Allocator, name: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.writeByte('/');
    for (name) |c| switch (c) {
        '~' => try aw.writer.writeAll("~0"),
        '/' => try aw.writer.writeAll("~1"),
        else => try aw.writer.writeByte(c),
    };
    return aw.written();
}

/// Where a REST call came in, for `respond`.
pub const Incoming = struct {
    op: []const u8,
    binding: Binding,
    /// The request path and query (for the `Link: rel="next"` URL).
    path: []const u8,
    query: []const u8 = "",
    head: bool = false,
};

/// The envelope response `res` of an op call as a plain REST response
/// (docs/rest-bindings.md section 6): success is the output itself with the binding's
/// status (`next_cursor` back in the body and in `Link: rel="next"`, `Location` from
/// its template); a plan is `{data, effects, commit_token, expires_at, commit}`; a 202
/// is `{code, title, detail, approval|job}` with `Location`; any other failure is
/// `application/problem+json` (RFC 9457) with the binding's status for its code. Every
/// answer carries `X-Trace-Id` and `Link: </_agent/trace/{id}>; rel="trace"`; cost and
/// truncation go in `X-Cost-Units`, `X-Cost-Remaining` and `X-Truncated`.
pub fn respond(arena: std.mem.Allocator, in: Incoming, res: host.Response) !host.Response {
    const env_v = std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{}) catch return res;
    if (env_v != .object) return res;
    const env = env_v.object;
    var headers: std.ArrayList(host.Header) = .empty;
    const trace: []const u8 = if (env.get("trace")) |t| (if (t == .string) t.string else "") else "";
    var links: std.ArrayList(u8) = .empty;
    if (trace.len > 0) {
        try headers.append(arena, .{ .name = "X-Trace-Id", .value = trace });
        try links.print(arena, "</_agent/trace/{s}>; rel=\"trace\"", .{trace});
    }
    if (env.get("cost")) |c| if (c == .object) {
        if (c.object.get("units")) |u| try headers.append(arena, .{ .name = "X-Cost-Units", .value = try std.json.Stringify.valueAlloc(arena, u, .{}) });
        if (c.object.get("remaining")) |u| try headers.append(arena, .{ .name = "X-Cost-Remaining", .value = try std.json.Stringify.valueAlloc(arena, u, .{}) });
    };
    var out: host.Response = .{ .status = res.status, .body = "", .replayed = res.replayed };
    const ok = if (env.get("ok")) |o| o == .bool and o.bool else false;
    if (ok) {
        if (env.get("truncated")) |t| if (t == .bool and t.bool) try headers.append(arena, .{ .name = "X-Truncated", .value = "true" });
        var data = env.get("data") orelse .null;
        if (env.get("plan")) |plan| {
            var o: std.json.ObjectMap = .empty;
            try o.put(arena, "data", data);
            if (plan == .object) {
                var pit = plan.object.iterator();
                while (pit.next()) |m| try o.put(arena, m.key_ptr.*, m.value_ptr.*);
            }
            try o.put(arena, "commit", .{ .string = try std.fmt.allocPrint(arena, "/op/{s}/commit", .{in.op}) });
            out.status = 200;
            out.body = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = o }, .{});
        } else {
            if (env.get("next_cursor")) |c| if (c == .string) {
                if (data == .object) try data.object.put(arena, "next_cursor", c);
                try links.print(arena, "{s}<{s}>; rel=\"next\"", .{ if (links.items.len > 0) ", " else "", try nextUrl(arena, in.path, in.query, c.string) });
            };
            out.status = in.binding.status;
            if (in.binding.location) |tpl| if (try fill(arena, tpl, data)) |loc| try headers.append(arena, .{ .name = "Location", .value = loc });
            if (out.status != 204) out.body = try std.json.Stringify.valueAlloc(arena, data, .{});
        }
    } else {
        const err = if (env.get("error")) |e| (if (e == .object) e.object else std.json.ObjectMap.empty) else std.json.ObjectMap.empty;
        const code: []const u8 = if (err.get("code")) |c| (if (c == .string) c.string else "") else "";
        if (res.status == 202) {
            // approval_required or job_started: where to look next.
            var o: std.json.ObjectMap = .empty;
            for ([_][]const u8{ "code", "title", "detail" }) |k| if (err.get(k)) |v| try o.put(arena, k, v);
            for ([_][]const u8{ "approval", "job" }) |k| if (env.get(k)) |v| {
                try o.put(arena, k, v);
                if (v == .string) try headers.append(arena, .{ .name = "Location", .value = v.string });
            };
            out.body = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = o }, .{});
        } else {
            if (res.status == 422) for (in.binding.errors) |e| {
                if (std.mem.eql(u8, e.code, code)) out.status = e.status;
            };
            var o: std.json.ObjectMap = .empty;
            try o.put(arena, "type", err.get("type") orelse .{ .string = "about:blank" });
            try o.put(arena, "title", err.get("title") orelse .{ .string = "" });
            try o.put(arena, "status", .{ .integer = out.status });
            for ([_][]const u8{ "detail", "code", "path", "retryable", "next", "retry_after" }) |k| if (err.get(k)) |v| try o.put(arena, k, v);
            // `error`: one line for clients that show `{"error": "..."}` as it is.
            try o.put(arena, "error", err.get("detail") orelse err.get("title") orelse .{ .string = "" });
            if (trace.len > 0) try o.put(arena, "trace", .{ .string = trace });
            if (err.get("retry_after")) |ra| if (ra == .integer) try headers.append(arena, .{ .name = "Retry-After", .value = try std.fmt.allocPrint(arena, "{d}", .{ra.integer}) });
            out.body = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = o }, .{});
            out.content_type = "application/problem+json";
        }
    }
    if (links.items.len > 0) try headers.append(arena, .{ .name = "Link", .value = links.items });
    out.headers = headers.items;
    if (in.head) out.body = "";
    return out;
}

/// `path?query` with `cursor` set to `cursor`.
fn nextUrl(arena: std.mem.Allocator, path: []const u8, query: []const u8, cursor: []const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.writeAll(path);
    try aw.writer.writeByte('?');
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        if (pair.len == 0 or std.mem.startsWith(u8, pair, "cursor=") or std.mem.eql(u8, pair, "cursor")) continue;
        try aw.writer.writeAll(pair);
        try aw.writer.writeByte('&');
    }
    try aw.writer.writeAll("cursor=");
    try std.Uri.Component.percentEncode(&aw.writer, cursor, isUnreserved);
    return aw.written();
}

fn isUnreserved(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '-' or c == '.' or c == '_' or c == '~';
}

/// `template` with each `{member}` replaced by that top-level member of `data` (a
/// string or number, percent-encoded); null when one is missing.
fn fill(arena: std.mem.Allocator, template: []const u8, data: std.json.Value) !?[]const u8 {
    if (data != .object) return null;
    var aw: std.Io.Writer.Allocating = .init(arena);
    var it = segments(template);
    while (it.next()) |s| {
        try aw.writer.writeByte('/');
        const name = param(s) orelse {
            try aw.writer.writeAll(s);
            continue;
        };
        const v = data.object.get(name) orelse return null;
        switch (v) {
            .string => |t| try std.Uri.Component.percentEncode(&aw.writer, t, isUnreserved),
            .integer => |n| try aw.writer.print("{d}", .{n}),
            .number_string => |t| try aw.writer.writeAll(t),
            else => return null,
        }
    }
    return aw.written();
}

/// The 405 answer for a path bound only to other methods.
pub fn methodNotAllowed(arena: std.mem.Allocator, trace: []const u8, allow: []const u8) !host.Response {
    var p = host.Problem.framework(405, "method_not_allowed", "Method not allowed on this route");
    p.detail = try std.fmt.allocPrint(arena, "this path answers {s}", .{allow});
    const env = try host.problemResponse(arena, trace, p);
    var res = try respond(arena, .{ .op = "", .binding = .{ .method = .GET, .path = "/" }, .path = "" }, env);
    var headers: std.ArrayList(host.Header) = .empty;
    try headers.appendSlice(arena, res.headers);
    try headers.append(arena, .{ .name = "Allow", .value = allow });
    res.headers = headers.items;
    return res;
}

/// What `openapiPaths` needs to know about one bound op.
pub const OpDoc = struct {
    name: []const u8,
    doc: []const u8,
    binding: Binding,
    /// The op's input and output JSON Schemas (JSON text).
    input_schema: []const u8,
    output_schema: []const u8,
    key_required: bool,
    /// Domain error codes (each answers 422 unless the binding maps it).
    error_codes: []const []const u8 = &.{},
    /// The output carries a page cursor (`next_cursor`).
    pages: bool = false,
    /// A live call can answer 202 (approval gate or job).
    may_accept: bool = false,
};

/// The OpenAPI 3.1 `paths` members of the bound ops, comma-separated and without the
/// enclosing braces (`"/invoices/{invoice_id}":{"get":{...},"delete":{...}}`), so a
/// framework splices them next to its `/op/{name}` paths; "" when no op is bound.
pub fn openapiPaths(gpa: std.mem.Allocator, ops: []const OpDoc) ![]const u8 {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    const arena = state.allocator();
    var paths: std.json.ObjectMap = .empty;
    for (ops) |op| {
        const b = op.binding;
        const item = try paths.getOrPut(arena, b.path);
        if (!item.found_existing) item.value_ptr.* = .{ .object = .empty };
        try item.value_ptr.object.put(arena, try std.ascii.allocLowerString(arena, @tagName(b.method)), try operation(arena, op));
    }
    if (paths.count() == 0) return gpa.dupe(u8, "");
    const whole = try std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = paths }, .{});
    return gpa.dupe(u8, whole[1 .. whole.len - 1]);
}

fn parseJson(arena: std.mem.Allocator, text: []const u8) !std.json.Value {
    return std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => .{ .object = .empty },
    };
}

const problem_schema =
    \\{"type":"object","required":["type","title","status"],"properties":{"type":{"type":"string"},"title":{"type":"string"},"status":{"type":"integer"},"detail":{"type":"string"},"code":{"type":"string"},"path":{"type":"string"},"retryable":{"type":"boolean"},"next":{"type":"array","items":{"type":"object","required":["op","why"],"properties":{"op":{"type":"string"},"why":{"type":"string"}}}},"retry_after":{"type":"integer"},"trace":{"type":"string"}}}
;

fn operation(arena: std.mem.Allocator, op: OpDoc) !std.json.Value {
    const b = op.binding;
    const input = try parseJson(arena, op.input_schema);
    const props: ?std.json.ObjectMap = if (input == .object) (if (input.object.get("properties")) |p| (if (p == .object) p.object else null) else null) else null;
    const required: []const std.json.Value = if (input == .object) (if (input.object.get("required")) |r| (if (r == .array) r.array.items else &.{}) else &.{}) else &.{};
    const isRequired = struct {
        fn f(req: []const std.json.Value, name: []const u8) bool {
            for (req) |r| if (r == .string and std.mem.eql(u8, r.string, name)) return true;
            return false;
        }
    }.f;

    var o: std.json.ObjectMap = .empty;
    const id = try std.mem.concat(arena, u8, &.{ op.name, "_http" });
    std.mem.replaceScalar(u8, id, '.', '_');
    try o.put(arena, "operationId", .{ .string = id });
    try o.put(arena, "summary", .{ .string = op.name });
    try o.put(arena, "description", .{ .string = op.doc });

    var params: std.json.Array = .init(arena);
    var body_props: std.json.ObjectMap = .empty;
    var body_required: std.json.Array = .init(arena);
    var whole_schema: std.json.Value = .null;
    if (props) |ps| {
        var it = ps.iterator();
        while (it.next()) |m| {
            const name = m.key_ptr.*;
            const in_path = isParam(b.path, name);
            if (b.body.member()) |whole| {
                if (std.mem.eql(u8, whole, name)) {
                    whole_schema = m.value_ptr.*;
                    continue;
                }
            } else if (!in_path and b.method != .GET and b.method != .DELETE) {
                try body_props.put(arena, name, m.value_ptr.*);
                if (isRequired(required, name)) try body_required.append(.{ .string = name });
                continue;
            }
            var p: std.json.ObjectMap = .empty;
            try p.put(arena, "name", .{ .string = name });
            try p.put(arena, "in", .{ .string = if (in_path) "path" else "query" });
            try p.put(arena, "required", .{ .bool = in_path or isRequired(required, name) });
            try p.put(arena, "schema", m.value_ptr.*);
            try params.append(.{ .object = p });
        }
    }
    try params.append(try parseJson(arena,
        \\{"name":"mode","in":"query","required":false,"schema":{"enum":["live","plan"]},"description":"plan: run without applying effects; the answer has a commit_token for POST /op/{name}/commit"}
    ));
    if (op.key_required) {
        try params.append(try parseJson(arena, if (b.key == .required)
            \\{"name":"Idempotency-Key","in":"header","required":true,"schema":{"type":"string","minLength":1},"description":"unique per intended change; reuse it to retry safely"}
        else
            \\{"name":"Idempotency-Key","in":"header","required":false,"schema":{"type":"string","minLength":1},"description":"optional: send one to retry safely; without it every call is a new one"}
        ));
    }
    try o.put(arena, "parameters", .{ .array = params });

    if (b.body != .members) {
        var media: std.json.ObjectMap = .empty;
        if (b.body == .raw) {
            try media.put(arena, "schema", try parseJson(arena, "{\"type\":\"string\",\"format\":\"binary\"}"));
        } else try media.put(arena, "schema", whole_schema);
        var content: std.json.ObjectMap = .empty;
        try content.put(arena, if (b.body == .raw) "application/octet-stream" else "application/json", .{ .object = media });
        var rb: std.json.ObjectMap = .empty;
        try rb.put(arena, "required", .{ .bool = true });
        try rb.put(arena, "content", .{ .object = content });
        try o.put(arena, "requestBody", .{ .object = rb });
    } else if (b.method != .GET and b.method != .DELETE) {
        var schema: std.json.ObjectMap = .empty;
        try schema.put(arena, "type", .{ .string = "object" });
        try schema.put(arena, "properties", .{ .object = body_props });
        if (body_required.items.len > 0) try schema.put(arena, "required", .{ .array = body_required });
        try schema.put(arena, "additionalProperties", .{ .bool = false });
        var media: std.json.ObjectMap = .empty;
        try media.put(arena, "schema", .{ .object = schema });
        var content: std.json.ObjectMap = .empty;
        try content.put(arena, "application/json", .{ .object = media });
        var rb: std.json.ObjectMap = .empty;
        try rb.put(arena, "required", .{ .bool = body_required.items.len > 0 });
        try rb.put(arena, "content", .{ .object = content });
        try o.put(arena, "requestBody", .{ .object = rb });
    }

    var responses: std.json.ObjectMap = .empty;
    var output = try parseJson(arena, op.output_schema);
    if (op.pages and output == .object) if (output.object.getPtr("properties")) |p| if (p.* == .object)
        try p.object.put(arena, "next_cursor", try parseJson(arena, "{\"type\":[\"string\",\"null\"]}"));
    const status_text = try std.fmt.allocPrint(arena, "{d}", .{b.status});
    if (b.status == 204) {
        try responses.put(arena, status_text, try parseJson(arena, "{\"description\":\"done; no body\"}"));
    } else {
        try responses.put(arena, status_text, try jsonResponse(arena, "the op's output", "application/json", output));
    }
    if (op.may_accept) try responses.put(arena, "202", try parseJson(arena,
        \\{"description":"accepted: waits for a human approval or runs as a job; Location names the URL to poll","content":{"application/json":{"schema":{"type":"object","properties":{"code":{"enum":["approval_required","job_started"]},"approval":{"type":"string"},"job":{"type":"string"}}}}}}
    ));
    const problem = try parseJson(arena, problem_schema);
    try responses.put(arena, "400", try jsonResponse(arena, "invalid_input", "application/problem+json", problem));
    if (op.key_required and b.key == .required) try responses.put(arena, "428", try jsonResponse(arena, "idempotency_key_required", "application/problem+json", problem));
    for (op.error_codes) |code| {
        var status: u16 = 422;
        for (b.errors) |e| if (std.mem.eql(u8, e.code, code)) {
            status = e.status;
        };
        const key = try std.fmt.allocPrint(arena, "{d}", .{status});
        const entry = try responses.getOrPut(arena, key);
        if (entry.found_existing) {
            const d = entry.value_ptr.object.get("description").?.string;
            try entry.value_ptr.object.put(arena, "description", .{ .string = try std.fmt.allocPrint(arena, "{s}, {s}", .{ d, code }) });
        } else entry.value_ptr.* = try jsonResponse(arena, code, "application/problem+json", problem);
    }
    try responses.put(arena, "default", try jsonResponse(arena, "a problem (RFC 9457) with the agent-contract code", "application/problem+json", problem));
    try o.put(arena, "responses", .{ .object = responses });
    return .{ .object = o };
}

fn jsonResponse(arena: std.mem.Allocator, description: []const u8, media_type: []const u8, schema: std.json.Value) !std.json.Value {
    var media: std.json.ObjectMap = .empty;
    try media.put(arena, "schema", schema);
    var content: std.json.ObjectMap = .empty;
    try content.put(arena, media_type, .{ .object = media });
    var r: std.json.ObjectMap = .empty;
    try r.put(arena, "description", .{ .string = description });
    try r.put(arena, "content", .{ .object = content });
    return .{ .object = r };
}

// Tests of the pure parts; the request path is tested through `App.handle` in root.zig.

const testing = std.testing;

const inv_fields = [_]Field{ .{ .name = "invoice_id", .kind = .string }, .{ .name = "limit", .kind = .integer }, .{ .name = "lines", .kind = .other } };

test "check: path syntax and reserved prefixes" {
    const facts: OpFacts = .{ .read_only = true };
    try testing.expect(check(.{ .method = .GET, .path = "/invoices/{invoice_id}", .fields = inv_fields[0..2] }, facts) == null);
    try testing.expectEqualStrings("http-path-syntax", check(.{ .method = .GET, .path = "invoices", .fields = inv_fields[0..2] }, facts).?.rule);
    try testing.expectEqualStrings("http-path-syntax", check(.{ .method = .GET, .path = "/invoices//x", .fields = inv_fields[0..2] }, facts).?.rule);
    try testing.expectEqualStrings("http-path-syntax", check(.{ .method = .GET, .path = "/invoices/x{invoice_id}", .fields = inv_fields[0..2] }, facts).?.rule);
    try testing.expectEqualStrings("http-path-syntax", check(.{ .method = .GET, .path = "/a/{invoice_id}/{invoice_id}", .fields = inv_fields[0..2] }, facts).?.rule);
    try testing.expectEqualStrings("http-reserved-path", check(.{ .method = .GET, .path = "/op/x", .fields = inv_fields[0..2] }, facts).?.rule);
    try testing.expectEqualStrings("http-reserved-path", check(.{ .method = .GET, .path = "/_agent/x", .fields = inv_fields[0..2] }, facts).?.rule);
}

test "check: parameters, methods, status, location, errors" {
    const read: OpFacts = .{ .read_only = true };
    const write: OpFacts = .{ .read_only = false, .error_codes = &.{"invoice_not_found"}, .output_fields = &.{"invoice_id"} };
    try testing.expectEqualStrings("http-param-unknown-field", check(.{ .method = .GET, .path = "/x/{nope}", .fields = &inv_fields }, read).?.rule);
    try testing.expectEqualStrings("http-param-type", check(.{ .method = .POST, .path = "/x/{lines}", .fields = &inv_fields }, write).?.rule);
    try testing.expectEqualStrings("http-get-read-only", check(.{ .method = .GET, .path = "/x/{invoice_id}", .fields = &inv_fields }, write).?.rule);
    try testing.expectEqualStrings("http-body-method", check(.{ .method = .DELETE, .path = "/x/{invoice_id}", .fields = &inv_fields }, write).?.rule);
    try testing.expectEqualStrings("http-reserved-field", check(.{ .method = .GET, .path = "/x", .fields = &.{.{ .name = "mode", .kind = .string }} }, read).?.rule);
    try testing.expect(check(.{ .method = .POST, .path = "/x", .fields = &.{.{ .name = "mode", .kind = .string }} }, write) == null);
    try testing.expectEqualStrings("http-status", check(.{ .method = .POST, .path = "/x", .status = 302 }, write).?.rule);
    try testing.expect(check(.{ .method = .POST, .path = "/x", .status = 201, .location = "/x/{invoice_id}" }, write) == null);
    try testing.expectEqualStrings("http-location-unknown-field", check(.{ .method = .POST, .path = "/x", .location = "/x/{id}" }, write).?.rule);
    try testing.expectEqualStrings("http-idempotency-gated", check(.{ .method = .POST, .path = "/x", .key = .optional }, .{ .read_only = false, .gated = true }).?.rule);
    try testing.expectEqualStrings("http-error-unknown", check(.{ .method = .POST, .path = "/x", .errors = &.{.{ .code = "gone", .status = 404 }} }, write).?.rule);
    try testing.expectEqualStrings("http-error-status", check(.{ .method = .POST, .path = "/x", .errors = &.{.{ .code = "invoice_not_found", .status = 200 }} }, write).?.rule);
    // The rules run at comptime, where bifrost turns them into compile errors.
    comptime std.debug.assert(check(.{ .method = .GET, .path = "/x/{nope}", .fields = &inv_fields }, read) != null);
}

fn noop(_: *const host.Call) host.Outcome {
    return .{ .ok = .{ .data = "null" } };
}

test "duplicate and match" {
    const routes = [_]host.Route{
        .{ .name = "a.get", .call = noop, .http = .{ .method = .GET, .path = "/invoices/{invoice_id}" } },
        .{ .name = "a.search", .call = noop, .http = .{ .method = .GET, .path = "/invoices/search" } },
        .{ .name = "a.delete", .call = noop, .http = .{ .method = .DELETE, .path = "/invoices/{id}" } },
        .{ .name = "a.other", .call = noop },
    };
    try testing.expect(duplicate(&routes) == null);
    const dup = [_]host.Route{ routes[0], .{ .name = "b", .call = noop, .http = .{ .method = .GET, .path = "/invoices/{x}" } } };
    try testing.expectEqual([2]usize{ 0, 1 }, duplicate(&dup).?);

    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const m = try match(arena, &routes, .GET, "/invoices/inv%20one");
    try testing.expectEqualStrings("a.get", m.found.route.name);
    try testing.expectEqualStrings("inv one", m.found.args[0].value);
    try testing.expectEqualStrings("a.search", (try match(arena, &routes, .GET, "/invoices/search")).found.route.name);
    try testing.expectEqualStrings("a.delete", (try match(arena, &routes, .DELETE, "/invoices/1")).found.route.name);
    try testing.expectEqualStrings("GET, DELETE, HEAD", (try match(arena, &routes, .PUT, "/invoices/1")).wrong_method);
    try testing.expect((try match(arena, &routes, .GET, "/invoices")) == .none);
    try testing.expect((try match(arena, &routes, .GET, "/invoices/")) == .none);
}

test "assemble: path, query, body, conversions and conflicts" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const get: Binding = .{ .method = .GET, .path = "/invoices/{invoice_id}", .fields = &inv_fields };
    const args = [_]Arg{.{ .name = "invoice_id", .value = "inv_1" }};
    try testing.expectEqualStrings("{\"invoice_id\":\"inv_1\",\"limit\":5,\"q\":\"a b\"}", (try assemble(arena, get, &args, "limit=5&mode=plan&q=a+b&fields=x", "")).ok);
    try testing.expectEqualStrings("/limit", (try assemble(arena, get, &args, "limit=x", "")).err.path.?);
    try testing.expectEqualStrings("/invoice_id", (try assemble(arena, get, &args, "invoice_id=other", "")).err.path.?);
    try testing.expect((try assemble(arena, get, &args, "invoice_id=inv_1", "")) == .ok);
    try testing.expectEqual(@as(u16, 400), (try assemble(arena, get, &args, "", "{}")).err.status);
    const post: Binding = .{ .method = .POST, .path = "/invoices/{invoice_id}/lines", .fields = &inv_fields };
    try testing.expectEqualStrings("{\"invoice_id\":\"inv_1\",\"lines\":[1]}", (try assemble(arena, post, &args, "", "{\"lines\":[1]}")).ok);
    try testing.expectEqualStrings("/invoice_id", (try assemble(arena, post, &args, "", "{\"invoice_id\":\"x\"}")).err.path.?);
    try testing.expectEqualStrings("", (try assemble(arena, post, &args, "", "[1]")).err.path.?);
    try testing.expectEqualStrings("", (try assemble(arena, post, &args, "", "{")).err.path.?);
}

test "respond: success, list, plan, 202, problems" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const b: Binding = .{ .method = .POST, .path = "/invoices", .status = 201, .location = "/invoices/{invoice_id}", .errors = &.{.{ .code = "customer_not_found", .status = 404 }} };
    const in: Incoming = .{ .op = "invoice.create", .binding = b, .path = "/invoices" };
    const created = try respond(arena, in, .{ .status = 200, .body = "{\"ok\":true,\"data\":{\"invoice_id\":\"inv 1\"},\"trace\":\"tr_1\",\"truncated\":false,\"cost\":{\"units\":2}}" });
    try testing.expectEqual(@as(u16, 201), created.status);
    try testing.expectEqualStrings("{\"invoice_id\":\"inv 1\"}", created.body);
    try testing.expectEqualStrings("X-Trace-Id", created.headers[0].name);
    try testing.expectEqualStrings("2", created.headers[1].value);
    try testing.expectEqualStrings("/invoices/inv%201", created.headers[2].value);
    try testing.expectEqualStrings("</_agent/trace/tr_1>; rel=\"trace\"", created.headers[3].value);

    const list = try respond(arena, .{ .op = "invoice.list", .binding = .{ .method = .GET, .path = "/invoices" }, .path = "/invoices", .query = "limit=1&cursor=a" }, .{ .status = 200, .body = "{\"ok\":true,\"data\":{\"items\":[]},\"next_cursor\":\"c/2\",\"trace\":\"tr_2\",\"truncated\":false}" });
    try testing.expectEqualStrings("{\"items\":[],\"next_cursor\":\"c/2\"}", list.body);
    try testing.expectEqualStrings("</_agent/trace/tr_2>; rel=\"trace\", </invoices?limit=1&cursor=c%2F2>; rel=\"next\"", list.headers[1].value);

    const plan = try respond(arena, in, .{ .status = 200, .body = "{\"ok\":true,\"data\":{\"invoice_id\":\"i\"},\"plan\":{\"effects\":[],\"commit_token\":\"ct_1\",\"expires_at\":\"t\"},\"trace\":\"tr_3\",\"truncated\":false}" });
    try testing.expectEqual(@as(u16, 200), plan.status);
    try testing.expectEqualStrings("{\"data\":{\"invoice_id\":\"i\"},\"effects\":[],\"commit_token\":\"ct_1\",\"expires_at\":\"t\",\"commit\":\"/op/invoice.create/commit\"}", plan.body);

    const gated = try respond(arena, in, .{ .status = 202, .body = "{\"ok\":false,\"trace\":\"tr_4\",\"error\":{\"type\":\"t\",\"code\":\"approval_required\",\"title\":\"A\",\"retryable\":false,\"next\":[]},\"approval\":\"/_agent/approvals/ap_1\"}" });
    try testing.expectEqual(@as(u16, 202), gated.status);
    try testing.expectEqualStrings("{\"code\":\"approval_required\",\"title\":\"A\",\"approval\":\"/_agent/approvals/ap_1\"}", gated.body);
    try testing.expectEqualStrings("/_agent/approvals/ap_1", gated.headers[1].value);

    const missing = try respond(arena, in, .{ .status = 422, .body = "{\"ok\":false,\"trace\":\"tr_5\",\"error\":{\"type\":\"urn:op:invoice.create:customer_not_found\",\"code\":\"customer_not_found\",\"title\":\"Customer not found\",\"path\":\"/customer_id\",\"retryable\":false,\"next\":[]}}" });
    try testing.expectEqual(@as(u16, 404), missing.status);
    try testing.expectEqualStrings("application/problem+json", missing.content_type);
    try testing.expectEqualStrings("{\"type\":\"urn:op:invoice.create:customer_not_found\",\"title\":\"Customer not found\",\"status\":404,\"code\":\"customer_not_found\",\"path\":\"/customer_id\",\"retryable\":false,\"next\":[],\"error\":\"Customer not found\",\"trace\":\"tr_5\"}", missing.body);

    const busy = try respond(arena, in, .{ .status = 429, .body = "{\"ok\":false,\"trace\":\"tr_6\",\"error\":{\"type\":\"t\",\"code\":\"budget_exceeded\",\"title\":\"B\",\"retryable\":true,\"next\":[],\"retry_after\":30}}" });
    try testing.expectEqualStrings("Retry-After", busy.headers[1].name);
    try testing.expectEqualStrings("30", busy.headers[1].value);
}

test "openapiPaths groups methods by path" {
    const docs = [_]OpDoc{
        .{ .name = "invoice.get", .doc = "Get.", .binding = .{ .method = .GET, .path = "/invoices/{invoice_id}", .errors = &.{.{ .code = "invoice_not_found", .status = 404 }} }, .input_schema = "{\"type\":\"object\",\"properties\":{\"invoice_id\":{\"type\":\"string\"}},\"required\":[\"invoice_id\"]}", .output_schema = "{\"type\":\"object\"}", .key_required = false, .error_codes = &.{"invoice_not_found"} },
        .{ .name = "invoice.delete", .doc = "Delete.", .binding = .{ .method = .DELETE, .path = "/invoices/{invoice_id}", .status = 204 }, .input_schema = "{\"type\":\"object\",\"properties\":{\"invoice_id\":{\"type\":\"string\"}}}", .output_schema = "{}", .key_required = true, .may_accept = true },
    };
    const text = try openapiPaths(testing.allocator, &docs);
    defer testing.allocator.free(text);
    const whole = try std.fmt.allocPrint(testing.allocator, "{{{s}}}", .{text});
    defer testing.allocator.free(whole);
    const v = try std.json.parseFromSlice(std.json.Value, testing.allocator, whole, .{});
    defer v.deinit();
    const item = v.value.object.get("/invoices/{invoice_id}").?.object;
    try testing.expect(item.get("get").?.object.get("responses").?.object.get("404") != null);
    try testing.expect(item.get("delete").?.object.get("responses").?.object.get("204") != null);
    try testing.expect(item.get("delete").?.object.get("responses").?.object.get("428") != null);
    const empty = try openapiPaths(testing.allocator, &.{});
    defer testing.allocator.free(empty);
    try testing.expectEqualStrings("", empty);
}

test "body modes: a whole JSON value or raw bytes into one member; limits" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    const fields = [_]Field{ .{ .name = "garden", .kind = .other }, .{ .name = "photo", .kind = .string }, .{ .name = "lang", .kind = .string } };
    const write: OpFacts = .{ .read_only = false };
    const put: Binding = .{ .method = .PUT, .path = "/garden", .fields = &fields, .body = .{ .value = "garden" } };
    try testing.expect(check(put, write) == null);
    try testing.expectEqualStrings("{\"lang\":\"en\",\"garden\":[1,{\"a\":2}]}", (try assemble(arena, put, &.{}, "lang=en", "[1,{\"a\":2}]")).ok);
    try testing.expectEqualStrings("/garden", (try assemble(arena, put, &.{}, "", "{")).err.path.?);
    const raw: Binding = .{ .method = .POST, .path = "/identify", .fields = &fields, .body = .{ .raw = "photo" }, .max_body = 4 };
    try testing.expect(check(raw, write) == null);
    try testing.expectEqualStrings("{\"photo\":\"AAH/\"}", (try assemble(arena, raw, &.{}, "", "\x00\x01\xff")).ok);
    try testing.expectEqual(@as(u16, 413), (try assemble(arena, raw, &.{}, "", "12345")).err.status);
    try testing.expectEqualStrings("http-body-raw-string", check(.{ .method = .POST, .path = "/x", .fields = &fields, .body = .{ .raw = "garden" } }, write).?.rule);
    try testing.expectEqualStrings("http-body-unknown-field", check(.{ .method = .POST, .path = "/x", .fields = &fields, .body = .{ .value = "nope" } }, write).?.rule);
    try testing.expectEqualStrings("http-body-method", check(.{ .method = .DELETE, .path = "/x", .fields = &.{}, .body = .{ .value = "garden" } }, write).?.rule);
}
