//! `host.Transport` implemented on http.zig. The only file that imports `httpz`;
//! swapping transports (e.g. for fourneau) means replacing this file alone.

const std = @import("std");
const httpz = @import("httpz");
const host = @import("root.zig");

/// Listen on `options.address:options.port` and answer every request with `app.handle`.
/// Blocks until the server stops.
pub fn serve(io: std.Io, gpa: std.mem.Allocator, app: *const host.App, options: host.ServeOptions) !void {
    const ip = std.Io.net.IpAddress.parse(options.address, options.port) catch {
        std.log.err("bifrost: invalid listen address \"{s}\"", .{options.address});
        return error.InvalidAddress;
    };
    var adapter: Adapter = .{ .app = app };
    var server = try httpz.Server(*Adapter).init(io, gpa, .{ .address = .{ .ip = ip } }, &adapter);
    defer server.deinit();
    defer server.stop();
    std.log.info("bifrost: listening on http://{s}:{d}", .{ options.address, options.port });
    try server.listen();
}

/// http.zig handler that takes over dispatch (no httpz routing) and defers to `App`.
const Adapter = struct {
    app: *const host.App,

    pub fn handle(self: *Adapter, req: *httpz.Request, res: *httpz.Response) void {
        const out = self.app.handle(req.arena, toHost(req));
        res.status = out.status;
        res.header("Content-Type", out.content_type);
        if (out.replayed) res.header("Idempotent-Replayed", "true");
        if (out.mcp_session) |sid| res.header("Mcp-Session-Id", sid);
        res.body = out.body;
    }
};

fn toHost(req: *httpz.Request) host.Request {
    return .{
        .method = switch (req.method) {
            .GET => .GET,
            .POST => .POST,
            else => .other,
        },
        .path = req.url.path,
        .query = req.url.query,
        .body = req.body() orelse "",
        .idempotency_key = req.header("idempotency-key"),
        .origin = req.header("origin"),
        .budget = if (req.header("x-agent-budget")) |b| std.fmt.parseInt(usize, std.mem.trim(u8, b, " "), 10) catch null else null,
    };
}

test "adapter maps an http.zig request through App.handle" {
    const testing = std.testing;
    const routes = [_]host.Route{.{ .name = "test.echo", .call = struct {
        fn call(c: *const host.Call) host.Outcome {
            return .{ .ok = .{ .data = if (c.idempotency_key) |k| (std.fmt.allocPrint(c.arena, "\"{s}\"", .{k}) catch "null") else "null" } };
        }
    }.call }};
    var store = try host.Store.open(":memory:");
    defer store.close();
    const app: host.App = .{ .io = testing.io, .routes = &routes, .store = &store };
    var adapter: Adapter = .{ .app = &app };

    var ht = httpz.testing.init(.{});
    defer ht.deinit();
    ht.req.method = .POST;
    ht.url("/op/test.echo");
    ht.header("idempotency-key", "k1");
    ht.body("{}");
    adapter.handle(ht.req, ht.res);

    try ht.expectStatus(200);
    const v = try ht.getJson();
    try testing.expect(v.object.get("ok").?.bool);
    try testing.expectEqualStrings("k1", v.object.get("data").?.string);
}
