//! `host.IoTransport`: HTTP/1.1 on `std.Io.net` and `std.http.Server`, with no other
//! dependency. Every socket operation, task and sleep goes through the `Io` it is given,
//! so the whole server (accept loop, connections, job worker) runs inside a simulated
//! `Io` such as norn's, under partitions and crashes. Select it with
//! `ServeOptions.transport = .std_io`; the default transport is http.zig (`http.zig`),
//! which uses its own threads and epoll loop and cannot be simulated.

const std = @import("std");
const Io = std.Io;
const net = Io.net;
const http = std.http;
const host = @import("root.zig");

/// The largest request body accepted by default (`App.max_body`); a larger one is
/// answered 413.
pub const max_body = 1 << 20;
/// The largest request head (request line and headers); a larger one closes the
/// connection, as http.zig does.
const head_buffer = 16 << 10;

/// Listen on `options.address:options.port` and answer every request with `app.handle`,
/// each connection in its own task, while a worker runs queued jobs (`App.runJobs`).
/// Blocks until canceled; canceling it cancels every connection and the worker.
pub fn serve(io: Io, gpa: std.mem.Allocator, app: *const host.App, options: host.ServeOptions) !void {
    const ip = net.IpAddress.parse(options.address, options.port) catch {
        std.log.err("bifrost: invalid listen address \"{s}\"", .{options.address});
        return error.InvalidAddress;
    };
    var server = try ip.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    std.log.info("bifrost: listening on http://{s}:{d} (std.Io transport)", .{ options.address, options.port });
    return serveOn(io, gpa, app, &server);
}

/// `serve` on a socket that is already listening, e.g. on port 0 in a test (read the
/// port from `server.socket.address`). Does not close `server`.
pub fn serveOn(io: Io, gpa: std.mem.Allocator, app: *const host.App, server: *net.Server) !void {
    var tasks: Io.Group = .init;
    defer tasks.cancel(io);
    try tasks.concurrent(io, runJobs, .{ io, gpa, app });
    while (true) {
        const s = server.accept(io) catch |err| switch (err) {
            error.Canceled => return err,
            else => {
                std.log.debug("bifrost: accept failed: {s}", .{@errorName(err)});
                continue;
            },
        };
        tasks.concurrent(io, serveConnection, .{ io, gpa, app, s }) catch |err| {
            std.log.warn("bifrost: dropping a connection: {s}", .{@errorName(err)});
            s.close(io);
        };
    }
}

/// The job worker: run queued jobs, then wait `job_poll_ns`, until canceled.
fn runJobs(io: Io, gpa: std.mem.Allocator, app: *const host.App) Io.Cancelable!void {
    while (true) {
        _ = app.runJobs(gpa) catch |err| std.log.err("bifrost: running jobs failed: {s}", .{@errorName(err)});
        try io.sleep(.fromNanoseconds(host.job_poll_ns), .awake);
    }
}

/// Serve requests on one connection until the peer closes it, asks to close it, or an
/// I/O error ends it. Each request gets its own arena.
fn serveConnection(io: Io, gpa: std.mem.Allocator, app: *const host.App, s: net.Stream) Io.Cancelable!void {
    defer s.close(io);
    const rbuf = gpa.alloc(u8, head_buffer) catch return;
    defer gpa.free(rbuf);
    var wbuf: [4096]u8 = undefined;
    var sr = s.reader(io, rbuf);
    var sw = s.writer(io, &wbuf);
    var server: http.Server = .init(&sr.interface, &sw.interface);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    while (true) {
        _ = arena_state.reset(.retain_capacity);
        var req = server.receiveHead() catch return;
        const keep_alive = req.head.keep_alive;
        handleOne(gpa, arena_state.allocator(), app, &req, s.socket.address) catch return;
        if (!keep_alive) return;
    }
}

/// One request: copy what `App.handle` needs out of the head (reading the body may reuse
/// its buffer), read the body, and send the answer.
fn handleOne(gpa: std.mem.Allocator, arena: std.mem.Allocator, app: *const host.App, req: *http.Server.Request, peer: net.IpAddress) !void {
    const target = try arena.dupe(u8, req.head.target);
    var headers: HeaderList = .{};
    var it = req.iterateHeaders();
    while (it.next()) |h| try headers.items.append(arena, .{
        .name = try std.ascii.allocLowerString(arena, h.name),
        .value = try arena.dupe(u8, h.value),
    });
    const method: host.Request.Method = switch (req.head.method) {
        .GET => .GET,
        .HEAD => .HEAD,
        .POST => .POST,
        .PUT => .PUT,
        .PATCH => .PATCH,
        .DELETE => .DELETE,
        .OPTIONS => .OPTIONS,
        else => .other,
    };

    var body: []const u8 = "";
    // RFC 9112 6.3: without Content-Length or chunked encoding a request has no body
    // (std.http would otherwise read a PUT or POST until the peer closes).
    if ((req.head.content_length orelse 0) > 0 or req.head.transfer_encoding == .chunked) {
        var tbuf: [256]u8 = undefined;
        const r = try req.readerExpectContinue(&tbuf);
        body = r.allocRemaining(arena, .limited(app.readLimit())) catch |err| switch (err) {
            error.StreamTooLong => return req.respond("request body too large\n", .{ .status = .payload_too_large, .keep_alive = false }),
            else => |e| return e,
        };
    } else if (req.server.reader.state == .received_head) {
        // No body to read or discard: the next request on the connection comes next
        // (std.http asserts a POST or PUT has a length before discarding one).
        req.server.reader.state = .ready;
    }

    const q = std.mem.indexOfScalar(u8, target, '?');
    const accept = headers.get("accept");
    const out = app.handle(arena, .{
        .method = method,
        .path = if (q) |i| target[0..i] else target,
        .query = if (q) |i| target[i + 1 ..] else "",
        .body = body,
        .idempotency_key = headers.get("idempotency-key"),
        .origin = headers.get("origin"),
        .caller = callerOf(arena, peer),
        .headers = .{ .ctx = &headers, .get = HeaderList.lookup },
        .event_stream = if (accept) |a| std.mem.indexOf(u8, a, "text/event-stream") != null else false,
        .budget = if (headers.get("x-agent-budget")) |b| std.fmt.parseInt(usize, std.mem.trim(u8, b, " "), 10) catch null else null,
    });
    if (out.live) |subject| return runLive(gpa, app, req, subject, out.live_query, headers.get("sec-websocket-key"));
    const status: http.Status = @fromBackingInt(@intCast(out.status));

    if (out.job_stream) |id| {
        // Server-sent events, one chunk per job status change, until the job ends.
        var sbuf: [1024]u8 = undefined;
        var bw = try req.respondStreaming(&sbuf, .{ .respond_options = .{
            .status = status,
            .extra_headers = &.{
                .{ .name = "content-type", .value = "text/event-stream" },
                .{ .name = "cache-control", .value = "no-cache" },
            },
        } });
        try bw.flush();
        const Sink = struct {
            bw: *http.BodyWriter,
            pub fn send(sink: @This(), bytes: []const u8) !void {
                try sink.bw.writer.writeAll(bytes);
                try sink.bw.flush();
            }
        };
        app.streamJob(gpa, id, Sink{ .bw = &bw }) catch |err| {
            std.log.debug("bifrost: job event stream ended: {s}", .{@errorName(err)});
            return err;
        };
        return bw.end();
    }

    const extra = try arena.alloc(http.Header, 3 + out.headers.len);
    var n: usize = 0;
    extra[n] = .{ .name = "content-type", .value = out.content_type };
    n += 1;
    if (out.replayed) {
        extra[n] = .{ .name = "idempotent-replayed", .value = "true" };
        n += 1;
    }
    if (out.mcp_session) |sid| {
        extra[n] = .{ .name = "mcp-session-id", .value = sid };
        n += 1;
    }
    for (out.headers) |h| {
        extra[n] = .{ .name = h.name, .value = h.value };
        n += 1;
    }
    try req.respond(out.body, .{ .status = status, .extra_headers = extra[0..n] });
}

/// The live channel on this connection: upgrade it, join the hub, then write what the
/// hub queues (and a ping every `ping_ns`) until the client goes away or the hub closes
/// it. A second task reads the client's frames (live-channel commands) and notices the
/// close.
/// `key` is the request's `Sec-WebSocket-Key` (the head was read, and its reader moved
/// on, before the call was answered, so `upgradeRequested` can no longer look).
fn runLive(gpa: std.mem.Allocator, app: *const host.App, req: *http.Server.Request, subject: []const u8, query: []const u8, ws_key: ?[]const u8) !void {
    const io = app.io;
    const key = ws_key orelse return req.respond("missing Sec-WebSocket-Key\n", .{ .status = .bad_request, .keep_alive = false });
    const hub = app.hub orelse return req.respond("no live channel\n", .{ .status = .not_found, .keep_alive = false });
    var ws = try req.respondWebSocket(.{ .key = key });
    try ws.flush();
    var outbox: host.live.Outbox = .{ .io = io, .gpa = gpa };
    defer outbox.deinit();
    const member = try hub.join(subject, outbox.sink());
    defer hub.leave(member);
    app.liveOpened(gpa, member, subject, query);
    var closed: std.atomic.Value(bool) = .init(false);
    var reader = try io.concurrent(readLive, .{ &ws, &closed, LiveReader{ .app = app, .gpa = gpa, .member = member, .subject = subject } });
    defer reader.cancel(io);
    const ping_ns: i96 = (app.live orelse host.live.Options{}).ping_ns;
    var last_ping = Io.Clock.awake.now(io).nanoseconds;
    while (!closed.load(.acquire)) {
        const msgs = outbox.take();
        defer {
            for (msgs) |m| gpa.free(m);
            gpa.free(msgs);
        }
        for (msgs) |m| try ws.writeMessage(m, .text);
        const code = outbox.close_code.load(.acquire);
        if (code != 0) {
            var payload: [2]u8 = undefined;
            std.mem.writeInt(u16, &payload, code, .big);
            ws.writeMessage(&payload, .connection_close) catch {};
            return;
        }
        const now = Io.Clock.awake.now(io).nanoseconds;
        if (now - last_ping >= ping_ns) {
            try ws.writeMessage("", .ping);
            last_ping = now;
        }
        try io.sleep(.fromNanoseconds(host.job_poll_ns), .awake);
    }
}

const LiveReader = struct { app: *const host.App, gpa: std.mem.Allocator, member: *host.live.Hub.Conn, subject: []const u8 };

fn readLive(ws: *http.Server.WebSocket, closed: *std.atomic.Value(bool), r: LiveReader) void {
    defer closed.store(true, .release);
    while (true) {
        const msg = ws.readSmallMessage() catch return;
        switch (msg.opcode) {
            .connection_close => return,
            .text => r.app.liveCommand(r.gpa, r.member, r.subject, msg.data),
            else => {},
        }
    }
}

/// A request's headers, names lowercased, for `host.Headers`.
const HeaderList = struct {
    items: std.ArrayList(http.Header) = .empty,

    fn get(l: *const HeaderList, name: []const u8) ?[]const u8 {
        for (l.items.items) |h| if (std.mem.eql(u8, h.name, name)) return h.value;
        return null;
    }

    fn lookup(ctx: *const anyopaque, name: []const u8) ?[]const u8 {
        const l: *const HeaderList = @ptrCast(@alignCast(ctx));
        return l.get(name);
    }
};

/// The peer's IP address without its port: who a cost budget charges.
fn callerOf(arena: std.mem.Allocator, address: net.IpAddress) ?[]const u8 {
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
    const a = try net.IpAddress.parse("10.1.2.3", 4321);
    try std.testing.expectEqualStrings("10.1.2.3", callerOf(arena.allocator(), a) orelse return error.TestUnexpectedResult);
}

/// Serve `routes` on 127.0.0.1 (a free port) over `std.testing.io`, send `raw` (which
/// must end the connection with `Connection: close`) and return everything the server
/// wrote back.
fn roundTrip(gpa: std.mem.Allocator, routes: []const host.Route, raw: []const u8) ![]u8 {
    const io = std.testing.io;
    var store = try host.Store.open(":memory:");
    defer store.close();
    const app: host.App = .{ .io = io, .routes = routes, .store = &store };
    const ip = try net.IpAddress.parse("127.0.0.1", 0);
    var server = try ip.listen(io, .{ .reuse_address = true });
    defer server.deinit(io);
    var running = try io.concurrent(serveOn, .{ io, gpa, &app, &server });
    defer _ = running.cancel(io) catch {};

    const conn = try server.socket.address.connect(io, .{ .mode = .stream });
    defer conn.close(io);
    var wbuf: [256]u8 = undefined;
    var w = conn.writer(io, &wbuf);
    try w.interface.writeAll(raw);
    try w.interface.flush();
    var rbuf: [1024]u8 = undefined;
    var r = conn.reader(io, &rbuf);
    return r.interface.allocRemaining(gpa, .limited(1 << 20));
}

const echo_routes = [_]host.Route{.{ .name = "test.echo", .idempotency_key_required = true, .call = struct {
    fn call(c: *const host.Call) host.Outcome {
        const text = std.fmt.allocPrint(c.arena, "{{\"key\":\"{s}\",\"input\":{s}}}", .{ c.idempotency_key orelse "", c.body }) catch return .{ .ok = .{ .data = "null" } };
        return .{ .ok = .{ .data = text } };
    }
}.call }};

test "std.Io transport: requests on one kept-alive connection reach App.handle" {
    const gpa = std.testing.allocator;
    const out = try roundTrip(gpa, &echo_routes, "POST /op/test.echo HTTP/1.1\r\nHost: t\r\nContent-Type: application/json\r\nIdempotency-Key: k1\r\nContent-Length: 7\r\n\r\n{\"a\":1}" ++
        "GET /_agent/ops/test.echo?x=1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer gpa.free(out);
    const second = std.mem.indexOfPos(u8, out, 1, "HTTP/1.1 ") orelse return error.TestExpectedSecondResponse;
    const first = out[0..second];
    try std.testing.expect(std.mem.startsWith(u8, first, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, first, "content-type: application/json\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "\"data\":{\"key\":\"k1\",\"input\":{\"a\":1}}") != null);
    // The descriptor route answers too (404 here: the test app has no descriptors).
    try std.testing.expect(std.mem.startsWith(u8, out[second..], "HTTP/1.1 404 "));
}

test "std.Io transport: a chunked request body is read whole" {
    const gpa = std.testing.allocator;
    const out = try roundTrip(gpa, &echo_routes, "POST /op/test.echo HTTP/1.1\r\nHost: t\r\nIdempotency-Key: k2\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n" ++
        "4\r\n{\"b\"\r\n3\r\n:2}\r\n0\r\n\r\n");
    defer gpa.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 200 OK\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "\"input\":{\"b\":2}") != null);
}

test "std.Io transport: a repeated Idempotency-Key is answered with Idempotent-Replayed" {
    const gpa = std.testing.allocator;
    const head = "POST /op/test.echo HTTP/1.1\r\nHost: t\r\nIdempotency-Key: k3\r\nContent-Length: 2\r\n";
    const out = try roundTrip(gpa, &echo_routes, head ++ "\r\n{}" ++ head ++ "Connection: close\r\n\r\n{}");
    defer gpa.free(out);
    const second = std.mem.indexOfPos(u8, out, 1, "HTTP/1.1 ") orelse return error.TestExpectedSecondResponse;
    try std.testing.expect(std.mem.indexOf(u8, out[0..second], "idempotent-replayed") == null);
    try std.testing.expect(std.mem.indexOf(u8, out[second..], "idempotent-replayed: true\r\n") != null);
}

const rest_routes = [_]host.Route{.{
    .name = "test.put",
    .idempotency_key_required = true,
    .http = .{ .method = .PUT, .path = "/things/{id}", .status = 201, .location = "/things/{id}", .key = .optional, .fields = &.{.{ .name = "id", .kind = .string }} },
    .call = struct {
        fn call(c: *const host.Call) host.Outcome {
            return .{ .ok = .{ .data = c.body } };
        }
    }.call,
}};

test "std.Io transport: REST routes get their status, headers and a DELETE answers 405 with Allow" {
    const gpa = std.testing.allocator;
    const out = try roundTrip(gpa, &rest_routes, "PUT /things/t1 HTTP/1.1\r\nHost: t\r\nContent-Length: 13\r\n\r\n{\"name\":\"n\"}\n" ++
        "DELETE /things/t1 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer gpa.free(out);
    const second = std.mem.indexOfPos(u8, out, 1, "HTTP/1.1 ") orelse return error.TestExpectedSecondResponse;
    const first = out[0..second];
    try std.testing.expect(std.mem.startsWith(u8, first, "HTTP/1.1 201 Created\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, first, "Location: /things/t1\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "X-Trace-Id: tr_") != null);
    try std.testing.expect(std.mem.indexOf(u8, first, "{\"id\":\"t1\",\"name\":\"n\"}") != null);
    try std.testing.expect(std.mem.startsWith(u8, out[second..], "HTTP/1.1 405 "));
    try std.testing.expect(std.mem.indexOf(u8, out[second..], "Allow: PUT\r\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, out[second..], "application/problem+json") != null);
}

test "std.Io transport: a PUT without Content-Length has no body and does not hang" {
    const gpa = std.testing.allocator;
    // Kept alive first: the reader must be ready for the next request on the connection.
    const out = try roundTrip(gpa, &rest_routes, "PUT /things/t1 HTTP/1.1\r\nHost: t\r\n\r\nPUT /things/t2 HTTP/1.1\r\nHost: t\r\nConnection: close\r\n\r\n");
    defer gpa.free(out);
    try std.testing.expect(std.mem.startsWith(u8, out, "HTTP/1.1 201 Created\r\n"));
    try std.testing.expect(std.mem.indexOf(u8, out, "{\"id\":\"t2\"}") != null);
}
