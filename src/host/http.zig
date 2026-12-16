//! `host.Transport` implemented on http.zig. The only file that imports `httpz`;
//! swapping transports (e.g. for fourneau) means replacing this file alone.

const std = @import("std");
const httpz = @import("httpz");
const host = @import("root.zig");

/// Listen on `options.address:options.port` and answer every request with `app.handle`,
/// while a worker runs queued jobs (`App.runJobs`). Blocks until the server stops.
pub fn serve(io: std.Io, gpa: std.mem.Allocator, app: *const host.App, options: host.ServeOptions) !void {
    const ip = std.Io.net.IpAddress.parse(options.address, options.port) catch {
        std.log.err("bifrost: invalid listen address \"{s}\"", .{options.address});
        return error.InvalidAddress;
    };
    var worker = try io.concurrent(runJobs, .{ io, gpa, app });
    defer worker.cancel(io);
    var adapter: Adapter = .{ .app = app, .gpa = gpa };
    const max_message = if (app.live) |l| l.max_message else 64 << 10;
    var server = try httpz.Server(*Adapter).init(io, gpa, .{
        .address = .{ .ip = ip },
        .request = .{ .max_body_size = app.readLimit() },
        .websocket = .{ .max_message_size = max_message },
    }, &adapter);
    defer server.deinit();
    // Stop once: on shutdown `stopOnShutdown` already has (a second stop writes to a
    // closed fd and logs an error).
    defer if (options.shutdown == null or !options.shutdown.?.isRequested()) server.stop();
    var stopper: ?std.Io.Future(void) = null;
    if (options.shutdown) |sd| stopper = try io.concurrent(stopOnShutdown, .{ io, app, sd, &server });
    defer if (stopper) |*f| f.cancel(io);
    std.log.info("bifrost: listening on http://{s}:{d}", .{ options.address, options.port });
    try server.listen();
}

/// On shutdown: close live connections with 1001, then stop the server (`listen`
/// returns).
fn stopOnShutdown(io: std.Io, app: *const host.App, sd: *const host.Shutdown, server: *httpz.Server(*Adapter)) void {
    sd.wait(io) catch return;
    std.log.info("bifrost: shutting down", .{});
    if (app.hub) |h| h.closeAll(1001);
    io.sleep(.fromNanoseconds(2 * host.job_poll_ns), .awake) catch {};
    server.stop();
}

/// The job worker: run queued jobs, then wait `job_poll_ns`, until cancelled.
fn runJobs(io: std.Io, gpa: std.mem.Allocator, app: *const host.App) void {
    while (true) {
        _ = app.runJobs(gpa) catch |err| std.log.err("bifrost: running jobs failed: {s}", .{@errorName(err)});
        io.sleep(.fromNanoseconds(host.job_poll_ns), .awake) catch return;
    }
}

/// http.zig handler that takes over dispatch (no httpz routing) and defers to `App`.
const Adapter = struct {
    app: *const host.App,
    gpa: std.mem.Allocator,

    pub const WebsocketHandler = LiveClient;

    pub fn handle(self: *Adapter, req: *httpz.Request, res: *httpz.Response) void {
        const out = self.app.handle(req.arena, toHost(req));
        if (out.live) |subject| {
            // The live channel: upgrade, then the connection joins the hub.
            const ctx: LiveClient.Context = .{ .app = self.app, .gpa = self.gpa, .hub = self.app.hub orelse return refuseUpgrade(res), .subject = subject, .query = out.live_query };
            if (!(httpz.upgradeWebsocket(LiveClient, req, res, &ctx) catch false)) refuseUpgrade(res);
            return;
        }
        res.status = out.status;
        if (out.job_stream) |id| {
            // Server-sent events, one chunk per job status change, until the job ends.
            res.header("Content-Type", "text/event-stream");
            res.header("Cache-Control", "no-cache");
            const Sink = struct {
                res: *httpz.Response,
                pub fn send(sink: @This(), bytes: []const u8) !void {
                    try sink.res.chunk(bytes);
                }
            };
            self.app.streamJob(self.gpa, id, Sink{ .res = res }) catch |err|
                std.log.debug("bifrost: job event stream ended: {s}", .{@errorName(err)});
            return;
        }
        res.header("Content-Type", out.content_type);
        if (out.replayed) res.header("Idempotent-Replayed", "true");
        if (out.mcp_session) |sid| res.header("Mcp-Session-Id", sid);
        for (out.headers) |h| res.header(h.name, h.value);
        res.body = out.body;
    }
};

fn refuseUpgrade(res: *httpz.Response) void {
    res.status = 400;
    res.header("Content-Type", "application/json");
    res.body = "{\"error\":\"not a WebSocket upgrade\"}";
}

/// One live-channel WebSocket: joins the hub after the handshake, leaves on close.
/// The hub writes to it from any thread (`websocket.Conn.write` takes its own lock).
const LiveClient = struct {
    conn: *httpz.websocket.Conn,
    app: *const host.App,
    gpa: std.mem.Allocator,
    hub: *host.live.Hub,
    /// Copies (the request's arena ends with the handshake).
    subject: []u8,
    query: []u8,
    member: ?*host.live.Hub.Conn = null,

    const Context = struct { app: *const host.App, gpa: std.mem.Allocator, hub: *host.live.Hub, subject: []const u8, query: []const u8 };

    pub fn init(conn: *httpz.websocket.Conn, ctx: *const Context) !LiveClient {
        const subject = try ctx.gpa.dupe(u8, ctx.subject);
        errdefer ctx.gpa.free(subject);
        return .{ .conn = conn, .app = ctx.app, .gpa = ctx.gpa, .hub = ctx.hub, .subject = subject, .query = try ctx.gpa.dupe(u8, ctx.query) };
    }

    pub fn afterInit(self: *LiveClient) !void {
        const m = try self.hub.join(self.subject, .{ .ctx = self.conn, .send = send, .ping = ping, .close = closeWith });
        self.member = m;
        self.app.liveOpened(self.gpa, m, self.subject, self.query);
    }

    /// A client's text frame: a live-channel command (`App.liveCommand`).
    pub fn clientMessage(self: *LiveClient, data: []const u8) !void {
        const m = self.member orelse return;
        self.app.liveCommand(self.gpa, m, self.subject, data);
    }

    pub fn close(self: *LiveClient) void {
        if (self.member) |m| self.hub.leave(m);
        self.member = null;
        self.gpa.free(self.subject);
        self.gpa.free(self.query);
        self.subject = &.{};
        self.query = &.{};
    }

    fn closeWith(ctx: *anyopaque, code: u16) void {
        const conn: *httpz.websocket.Conn = @ptrCast(@alignCast(ctx));
        conn.close(.{ .code = code }) catch {};
    }

    fn send(ctx: *anyopaque, message: []const u8) void {
        const conn: *httpz.websocket.Conn = @ptrCast(@alignCast(ctx));
        conn.write(message) catch {};
    }

    fn ping(ctx: *anyopaque) void {
        const conn: *httpz.websocket.Conn = @ptrCast(@alignCast(ctx));
        conn.writePing(@constCast("")) catch {};
    }
};

fn toHost(req: *httpz.Request) host.Request {
    return .{
        .method = switch (req.method) {
            .GET => .GET,
            .HEAD => .HEAD,
            .POST => .POST,
            .PUT => .PUT,
            .PATCH => .PATCH,
            .DELETE => .DELETE,
            .OPTIONS => .OPTIONS,
            else => .other,
        },
        .path = req.url.path,
        .query = req.url.query,
        .body = req.body() orelse "",
        .idempotency_key = req.header("idempotency-key"),
        .origin = req.header("origin"),
        .caller = callerOf(req.arena, req.address),
        .headers = .{ .ctx = req, .get = headerOf },
        .event_stream = if (req.header("accept")) |a| std.mem.indexOf(u8, a, "text/event-stream") != null else false,
        .budget = if (req.header("x-agent-budget")) |b| std.fmt.parseInt(usize, std.mem.trim(u8, b, " "), 10) catch null else null,
    };
}

/// `host.Headers.get` over an http.zig request (names are lowercase there too).
fn headerOf(ctx: *const anyopaque, name: []const u8) ?[]const u8 {
    const req: *httpz.Request = @ptrCast(@alignCast(@constCast(ctx)));
    return req.header(name);
}

/// The peer's IP address without its port: who a cost budget charges.
fn callerOf(arena: std.mem.Allocator, address: std.Io.net.IpAddress) ?[]const u8 {
    var a = address;
    switch (a) {
        inline .ip4, .ip6 => |*x| x.port = 0,
    }
    const text = std.fmt.allocPrint(arena, "{f}", .{a}) catch return null;
    return if (std.mem.endsWith(u8, text, ":0")) text[0 .. text.len - 2] else text;
}

test "callerOf drops the port" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = try std.Io.net.IpAddress.parse("10.1.2.3", 4321);
    try std.testing.expectEqualStrings("10.1.2.3", callerOf(arena.allocator(), a) orelse return error.TestUnexpectedResult);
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
    var adapter: Adapter = .{ .app = &app, .gpa = testing.allocator };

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

test "adapter hands the request's headers to App.caller_of" {
    const testing = std.testing;
    const routes = [_]host.Route{.{ .name = "test.priced", .cost = 1, .call = struct {
        fn call(_: *const host.Call) host.Outcome {
            return .{ .ok = .{ .data = "null" } };
        }
    }.call }};
    var store = try host.Store.open(":memory:");
    defer store.close();
    const app: host.App = .{
        .io = testing.io,
        .routes = &routes,
        .store = &store,
        .cost_budget = .{ .units = 1 },
        .caller_of = host.callers.header("x-agent-id"),
    };
    var adapter: Adapter = .{ .app = &app, .gpa = testing.allocator };

    // Each agent gets its own one-unit budget, whatever the address.
    for ([_][]const u8{ "a", "b" }) |agent| {
        var ht = httpz.testing.init(.{});
        defer ht.deinit();
        ht.req.method = .POST;
        ht.url("/op/test.priced");
        ht.header("x-agent-id", agent);
        ht.body("{}");
        adapter.handle(ht.req, ht.res);
        try ht.expectStatus(200);
    }
    var again = httpz.testing.init(.{});
    defer again.deinit();
    again.req.method = .POST;
    again.url("/op/test.priced");
    again.header("x-agent-id", "a");
    again.body("{}");
    adapter.handle(again.req, again.res);
    try again.expectStatus(429);
}

test "adapter writes a REST route's status and headers" {
    const testing = std.testing;
    const routes = [_]host.Route{.{
        .name = "test.get",
        .http = .{ .method = .GET, .path = "/things/{id}", .fields = &.{.{ .name = "id", .kind = .string }} },
        .call = struct {
            fn call(c: *const host.Call) host.Outcome {
                return .{ .ok = .{ .data = c.body } };
            }
        }.call,
    }};
    var store = try host.Store.open(":memory:");
    defer store.close();
    const app: host.App = .{ .io = testing.io, .routes = &routes, .store = &store };
    var adapter: Adapter = .{ .app = &app, .gpa = testing.allocator };

    var ht = httpz.testing.init(.{});
    defer ht.deinit();
    ht.req.method = .GET;
    ht.url("/things/t9");
    adapter.handle(ht.req, ht.res);
    try ht.expectStatus(200);
    try ht.expectHeader("Content-Type", "application/json");
    try testing.expect(ht.res.headers.get("X-Trace-Id") != null);
    const v = try ht.getJson();
    try testing.expectEqualStrings("t9", v.object.get("id").?.string);
}
