//! MCP over Streamable HTTP at `/mcp`: one tool per operation.
//!
//! Supports `initialize`, `notifications/*`, `ping`, `tools/list` and `tools/call`, each
//! answered with a single `application/json` JSON-RPC response (no SSE stream; `GET /mcp`
//! is 405 as the transport allows). `tools/call` runs the operation through
//! `App.run`, so it gets the same store transaction, idempotency and errors as
//! `POST /op/{name}`; ops that need an Idempotency-Key take it as the
//! `idempotency_key` argument.

const std = @import("std");
const root = @import("root.zig");

pub const protocol_versions = [_][]const u8{ "2025-11-25", "2025-06-18", "2025-03-26" };
pub const key_argument = "idempotency_key";

const Value = std.json.Value;

pub fn handle(app: *const root.App, arena: std.mem.Allocator, req: root.Request, trace: []const u8) !root.Response {
    if (req.origin) |origin| {
        if (!originAllowed(app, origin)) return rpcError(arena, 403, null, -32600, "Origin not allowed");
    }
    if (req.method != .POST) {
        var p = root.Problem.framework(405, "method_not_allowed", "MCP is served over POST only");
        p.detail = "this server sends no SSE stream; POST JSON-RPC messages to /mcp";
        return root.problemResponse(arena, trace, p);
    }

    const msg = std.json.parseFromSliceLeaky(Value, arena, req.body, .{}) catch
        return rpcError(arena, 400, null, -32700, "Parse error");
    if (msg != .object) return rpcError(arena, 400, null, -32600, "Expected one JSON-RPC message object (batches are not supported)");
    const obj = msg.object;

    const method = switch (obj.get("method") orelse .null) {
        .string => |m| m,
        else => return rpcError(arena, 400, obj.get("id"), -32600, "Missing method"),
    };
    const id = obj.get("id") orelse return .{ .status = 202, .body = "" }; // notification
    const params: ?std.json.ObjectMap = switch (obj.get("params") orelse .null) {
        .object => |o| o,
        else => null,
    };

    if (std.mem.eql(u8, method, "initialize")) return initialize(app, arena, id, params);
    if (std.mem.eql(u8, method, "ping")) return rpcResult(arena, id, "{}");
    if (std.mem.eql(u8, method, "tools/list")) {
        return rpcResult(arena, id, try std.fmt.allocPrint(arena, "{{\"tools\":{s}}}", .{app.docs.mcp_tools}));
    }
    if (std.mem.eql(u8, method, "tools/call")) return callTool(app, arena, id, params orelse return rpcError(arena, 200, id, -32602, "tools/call needs params"), trace);
    return rpcError(arena, 200, id, -32601, "Method not found");
}

fn originAllowed(app: *const root.App, origin: []const u8) bool {
    for (app.allowed_origins) |o| if (std.mem.eql(u8, o, origin)) return true;
    const rest = if (std.mem.startsWith(u8, origin, "http://")) origin[7..] else if (std.mem.startsWith(u8, origin, "https://")) origin[8..] else return false;
    const host_end = if (std.mem.startsWith(u8, rest, "[")) (std.mem.indexOfScalar(u8, rest, ']') orelse return false) + 1 else std.mem.indexOfScalar(u8, rest, ':') orelse rest.len;
    const h = rest[0..host_end];
    return std.mem.eql(u8, h, "localhost") or std.mem.eql(u8, h, "127.0.0.1") or std.mem.eql(u8, h, "[::1]");
}

fn initialize(app: *const root.App, arena: std.mem.Allocator, id: Value, params: ?std.json.ObjectMap) !root.Response {
    var version: []const u8 = protocol_versions[0];
    if (params) |p| if (p.get("protocolVersion")) |v| if (v == .string) {
        for (protocol_versions) |known| if (std.mem.eql(u8, known, v.string)) {
            version = known;
        };
    };
    const info = app.docs.info;
    const result = try std.json.Stringify.valueAlloc(arena, .{
        .protocolVersion = version,
        .capabilities = .{ .tools = .{ .listChanged = false } },
        .serverInfo = .{ .name = info.name, .version = info.version },
        .instructions = try std.fmt.allocPrint(arena, "{s}{s}Every tool is one operation; tools with side effects need a unique idempotency_key argument (reuse it to retry). Errors carry `next`: tools that help fix them.", .{ info.description, if (info.description.len > 0) "\n\n" else "" }),
    }, .{});
    return rpcResult(arena, id, result);
}

fn callTool(app: *const root.App, arena: std.mem.Allocator, id: Value, params: std.json.ObjectMap, trace: []const u8) !root.Response {
    const name = switch (params.get("name") orelse .null) {
        .string => |n| n,
        else => return rpcError(arena, 200, id, -32602, "tools/call needs a string name"),
    };
    const r = app.find(name) orelse
        return rpcError(arena, 200, id, -32602, try std.fmt.allocPrint(arena, "Unknown tool: {s}", .{name}));
    var args: std.json.ObjectMap = switch (params.get("arguments") orelse Value{ .object = .empty }) {
        .object => |o| o,
        else => return rpcError(arena, 200, id, -32602, "arguments must be an object"),
    };

    var key: ?[]const u8 = null;
    if (r.idempotency_key_required) {
        if (args.fetchSwapRemove(key_argument)) |kv| {
            if (kv.value == .string and kv.value.string.len > 0) key = kv.value.string;
        }
        if (key == null) {
            var p = root.Problem.framework(428, "idempotency_key_required", "idempotency_key argument required");
            p.path = "/" ++ key_argument;
            p.detail = try std.fmt.allocPrint(arena, "\"{s}\" has side effects; pass a unique idempotency_key and reuse it on retries", .{r.name});
            return toolResult(arena, id, try root.problemResponse(arena, trace, p));
        }
    }
    const body = try std.json.Stringify.valueAlloc(arena, Value{ .object = args }, .{});
    return toolResult(arena, id, try app.run(arena, r, .live, body, key, trace));
}

/// Wrap an `/op` envelope as an MCP tool result: `data` as structured and text content
/// on success; the problem as text with `isError` on failure.
fn toolResult(arena: std.mem.Allocator, id: Value, res: root.Response) !root.Response {
    const env = std.json.parseFromSliceLeaky(Value, arena, res.body, .{}) catch return rpcError(arena, 200, id, -32603, "Internal error");
    const ok = env.object.get("ok").?.bool;
    const payload = env.object.get(if (ok) "data" else "error") orelse .null;
    const text = try std.json.Stringify.valueAlloc(arena, payload, .{});
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"content\":[{\"type\":\"text\",\"text\":");
    try std.json.Stringify.value(text, .{}, w);
    try w.writeAll("}]");
    if (ok) {
        try w.writeAll(",\"structuredContent\":");
        try w.writeAll(text);
    }
    try w.print(",\"isError\":{s},\"_meta\":{{\"trace\":", .{if (ok) "false" else "true"});
    try std.json.Stringify.value(env.object.get("trace") orelse .null, .{}, w);
    try w.writeAll("}}");
    return rpcResult(arena, id, aw.written());
}

fn rpcResult(arena: std.mem.Allocator, id: Value, result: []const u8) !root.Response {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try std.json.Stringify.value(id, .{}, w);
    try w.writeAll(",\"result\":");
    try w.writeAll(result);
    try w.writeAll("}");
    return .{ .status = 200, .body = aw.written() };
}

fn rpcError(arena: std.mem.Allocator, status: u16, id: ?Value, code: i32, message: []const u8) !root.Response {
    const body = try std.json.Stringify.valueAlloc(arena, .{
        .jsonrpc = "2.0",
        .id = id orelse .null,
        .@"error" = .{ .code = code, .message = message },
    }, .{});
    return .{ .status = status, .body = body };
}

const testing = std.testing;

test "originAllowed" {
    const app: root.App = .{ .io = testing.io, .routes = &.{}, .store = undefined, .allowed_origins = &.{"https://ok.example"} };
    try testing.expect(originAllowed(&app, "http://localhost:3000"));
    try testing.expect(originAllowed(&app, "http://127.0.0.1"));
    try testing.expect(originAllowed(&app, "http://[::1]:8080"));
    try testing.expect(originAllowed(&app, "https://ok.example"));
    try testing.expect(!originAllowed(&app, "https://evil.example"));
    try testing.expect(!originAllowed(&app, "http://localhost.evil.example"));
}
