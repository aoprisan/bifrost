//! bifrost_host: the shared host core used by bifrost (Zig) and galdr (Roc).
//!
//! Owns transport, the SQLite store, idempotency records, commit tokens and traces.
//! It knows nothing about how operations are declared; it routes `POST /op/{name}` to a
//! table of `Route`s built by the caller and wraps every answer in the contract envelope
//! (docs/agent-contract.md section 3). Must not import `bifrost`.

const std = @import("std");

/// The HTTP transport. Any replacement (e.g. fourneau) must offer the same
/// `serve(io, gpa, app, options) !void` that turns each HTTP request into a
/// `Request`, calls `App.handle` and writes the returned `Response` unchanged.
pub const Transport = @import("http.zig");

/// HTTP/1.1 on `std.Io.net` and `std.http.Server`: every socket operation, task and
/// sleep goes through the `Io` it is given, so the server runs inside a simulated `Io`
/// (norn). Same `serve` as `Transport`. Chosen with `ServeOptions.transport = .std_io`.
pub const IoTransport = @import("io_http.zig");

/// Which transport `serve` runs.
pub const TransportKind = enum {
    /// http.zig (`Transport`): its own threads and epoll loop. The default.
    httpz,
    /// `IoTransport`: plain `std.Io`, so it can run under a simulated `Io` such as norn.
    std_io,
};

fn migrateStore(gpa: std.mem.Allocator, store: *Store, list: []const migrate.Migration, now_ns: i64) !void {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    switch (try migrate.run(store, gpa, arena_state.allocator(), list, now_ns, false)) {
        .refused => |why| {
            log.err("not starting: {s}", .{why});
            return error.MigrationRefused;
        },
        .applied => |all| for (all) |m| log.info("migration \"{s}\": {d} {s} records read, {d} changed, {d} deleted", .{ m.name, m.read, m.table, m.changed, m.deleted }),
    }
}

/// Serve `app` on the transport `options.transport` names, until canceled or the
/// server fails.
/// `options.cors`, `options.live`, `options.max_body`, `options.trusted_proxies` and
/// `options.context_headers` fill the app's fields it leaves unset, and the live
/// channel's hub is made here when `live` is set and the app has none.
pub fn serve(io: std.Io, gpa: std.mem.Allocator, app: *const App, options: ServeOptions) !void {
    var a = app.*;
    a.store.stopping.store(false, .release);
    const lock = try lockDatabase(io, gpa, a.store);
    defer lock.release(io);
    if (a.site == null) a.site = options.site;
    if (a.cors == null) a.cors = options.cors;
    if (a.live == null) a.live = options.live;
    if (options.trace != .all) a.trace = options.trace;
    a.store.durable = options.durable_writes;
    a.store.sync(true);
    if (options.retry_window_ns != default_retry_window_ns) a.retry_window_ns = options.retry_window_ns;
    if (options.not_found != .agent) a.not_found = options.not_found;
    for (options.memory_tables) |t| a.store.markMemory(t);
    for (options.indexes) |t| a.store.declareIndexes(t.table, t.indexes);
    try migrateStore(gpa, a.store, options.migrations, a.nowNs());
    try a.store.openReaders(gpa, options.readers);
    defer a.store.closeReaders();
    if (options.group_commit) try a.store.openFlusher(io, gpa);
    defer a.store.closeFlusher(io);
    if (options.in_doubt_ns != default_in_doubt_ns) a.in_doubt_ns = options.in_doubt_ns;
    var orphans: std.heap.ArenaAllocator = .init(gpa);
    defer orphans.deinit();
    const doubt = try a.store.loadHeld(orphans.allocator(), a.nowNs() +| a.in_doubt_ns);
    defer a.store.dropOrphans(io);
    if (doubt > 0) log.warn("{d} calls were waiting for an outside service when the server died; their records wait up to {d} s for them to be sent again", .{ doubt, @divFloor(a.in_doubt_ns, std.time.ns_per_s) });
    if (options.max_replay != App.default_max_replay) a.max_replay = options.max_replay;
    const cut = try a.settleCutApprovals(gpa);
    if (cut > 0) log.warn("{d} approved calls were cut off when the server died; they wait for approval again", .{cut});
    if (options.max_body != (ServeOptions{}).max_body) a.max_body = options.max_body;
    if (a.context_headers.len == 0) a.context_headers = options.context_headers;
    if (options.trusted_proxies.ptr != (ServeOptions{}).trusted_proxies.ptr) a.trusted_proxies = options.trusted_proxies;
    var hub: live_mod.Hub = undefined;
    const own_hub = a.hub == null and a.live != null;
    if (own_hub) {
        hub = live_mod.Hub.init(io, gpa, a.live.?);
        a.hub = &hub;
    }
    defer if (own_hub) hub.deinit();
    var counted: metrics.Metrics = undefined;
    if (options.metrics) |m| {
        counted = try .init(io, gpa, a.routes);
        a.metrics = &counted;
        a.metrics_options = m;
    }
    defer if (options.metrics != null) counted.deinit();
    var o = options;
    o.max_body = a.max_body;

    // App tasks (feeds), stopped after the transport: they get `shutdown_grace_ns`.
    var tasks: feed.Tasks = .{};
    const fd: Feed = .{ .io = io, .gpa = gpa, .store = a.store, .hub = a.hub };
    try tasks.start(io, gpa, fd, options.shutdown, options.tasks);
    defer tasks.stop(io, options.shutdown_grace_ns);
    // The live channel's clock: throttled messages and pings.
    var ticker: ?std.Io.Future(std.Io.Cancelable!void) = null;
    if (a.hub) |h| ticker = try io.concurrent(live_mod.Hub.tick, .{ h, (a.live orelse live_mod.Options{}).ping_ns, job_poll_ns });
    defer if (ticker) |*t| t.cancel(io) catch {};

    var approver = try io.concurrent(runApprovals, .{ io, gpa, &a });
    defer approver.cancel(io) catch {};

    // Scheduled ops, on both transports.
    const schedule = try gpa.alloc(Scheduled, a.routes.len);
    defer gpa.free(schedule);
    @memset(schedule, .{});
    var clockwork: ?std.Io.Future(std.Io.Cancelable!void) = null;
    if (a.hasSchedules()) clockwork = try io.concurrent(runSchedule, .{ io, gpa, &a, schedule });
    defer if (clockwork) |*c| c.cancel(io) catch {};

    switch (options.transport) {
        .httpz => return Transport.serve(io, gpa, &a, o),
        .std_io => {
            const sd = options.shutdown orelse return IoTransport.serve(io, gpa, &a, o);
            const Done = union(enum) { served: anyerror!void, stop: std.Io.Cancelable!void };
            var buf: [2]Done = undefined;
            var sel: std.Io.Select(Done) = .init(io, &buf);
            try sel.concurrent(.served, IoTransport.serve, .{ io, gpa, &a, o });
            try sel.concurrent(.stop, feed.Shutdown.wait, .{ sd, io });
            const first = sel.await() catch |err| {
                sel.cancelDiscard();
                return err;
            };
            switch (first) {
                .served => |r| {
                    sel.cancelDiscard();
                    return r;
                },
                .stop => {
                    std.log.info("bifrost: shutting down", .{});
                    a.store.stopping.store(true, .release);
                    if (a.hub) |h| h.closeAll(1001);
                    // Let the close frames go out before the connections are canceled.
                    io.sleep(.fromNanoseconds(2 * job_poll_ns), .awake) catch {};
                    sel.cancelDiscard();
                    return;
                },
            }
        },
    }
}

/// Claims on records live in the server's memory, so two servers on one database could
/// both charge for one invoice. Waits 15 s, for a restart that overlaps, or for an
/// approval that runs its call in the shell (`App.decideBeside`).
fn lockDatabase(io: std.Io, gpa: std.mem.Allocator, store: *Store) !ServerLock {
    var state: std.heap.ArenaAllocator = .init(gpa);
    defer state.deinit();
    for (0..300) |_| {
        if (try ServerLock.take(io, state.allocator(), store)) |l| return l;
        try io.sleep(.fromMilliseconds(50), .awake);
    }
    log.err("another process is serving this database", .{});
    return error.DatabaseInUse;
}

/// Runs the calls that `App.decideBeside` left for the server, until canceled.
fn runApprovals(io: std.Io, gpa: std.mem.Allocator, app: *const App) std.Io.Cancelable!void {
    while (true) {
        _ = app.runApproved(gpa) catch |err| log.err("running an approved call failed: {s}", .{@errorName(err)});
        if (app.store.stopping.load(.acquire)) return error.Canceled;
        try io.sleep(.fromNanoseconds(job_poll_ns), .awake);
    }
}

/// Runs the scheduled ops (`Route.every_ns`) as they come due, until canceled.
fn runSchedule(io: std.Io, gpa: std.mem.Allocator, app: *const App, state: []Scheduled) std.Io.Cancelable!void {
    while (true) {
        if (app.store.stopping.load(.acquire)) return error.Canceled;
        _ = app.runSchedules(gpa, state) catch |err| log.err("running scheduled ops failed: {s}", .{@errorName(err)});
        try io.sleep(.fromNanoseconds(job_poll_ns), .awake);
    }
}

/// App tasks, feed writes and shutdown (`ServeOptions.tasks`, docs/feeds.md).
pub const feed = @import("feed.zig");
/// One app task (`ServeOptions.tasks`).
pub const Task = feed.Task;
/// What a running task gets: its `Feed`, `sleep`, `now`, an arena per turn.
pub const TaskCtx = feed.TaskCtx;
/// Writes from outside any call (`Feed.put`, `Feed.batch`, `Feed.publish`).
pub const Feed = feed.Feed;
/// A shutdown request (`ServeOptions.shutdown`).
pub const Shutdown = feed.Shutdown;

/// Which calls keep a trace (`ServeOptions.trace`, `Route.trace`).
pub const TraceMode = enum {
    /// Every call (the agent contract, section 9). The default.
    all,
    /// Calls of ops with effects (those that require an Idempotency-Key), and every
    /// call that fails: a read-heavy app's GETs leave nothing in the database.
    writes,
    /// Only calls that fail.
    errors,
};

/// How paths that nothing serves are answered (`ServeOptions.not_found`).
pub const NotFound = enum {
    /// The agent envelope (`{"ok":false,"error":{...}}`). The default.
    agent,
    /// `application/problem+json` with a string `error`, as REST routes answer
    /// (`/op/...` keeps the agent 404). For apps whose clients are not agents.
    rest,
};

/// Install SIGINT and SIGTERM handlers that request `s` (`bf.run` does). POSIX only;
/// a no-op elsewhere.
pub fn handleSignals(s: *Shutdown) void {
    if (comptime !(builtin.os.tag == .linux or builtin.os.tag.isDarwin() or builtin.os.tag == .freebsd)) return;
    signal_target = s;
    const act: std.posix.Sigaction = .{
        .handler = .{ .handler = onSignal },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &act, null);
    std.posix.sigaction(.TERM, &act, null);
}

var signal_target: ?*Shutdown = null;

fn onSignal(_: std.posix.SIG) callconv(.c) void {
    if (signal_target) |s| s.request();
}

const builtin = @import("builtin");

/// The SQLite binding behind `Store`.
pub const sqlite = @import("sqlite.zig");

pub const EffectKind = enum { insert, update, delete, external, money, irreversible };

/// One effect, as shown to a caller in a plan and stored in a trace.
pub const Effect = struct {
    kind: EffectKind,
    target: []const u8,
    summary: []const u8,
};

/// Mode a request runs in. In `.plan`, writes and external calls are recorded, not applied.
pub const Mode = enum { live, plan };

/// Who the app is, for OpenAPI `info`, the agent card, llms.txt and MCP `serverInfo`.
pub const Info = struct {
    name: []const u8 = "bifrost app",
    description: []const u8 = "",
    version: []const u8 = "0.0.0",
    /// Absolute base URL for the agent card; null means unknown.
    public_url: ?[]const u8 = null,
};

/// One op descriptor (JSON), served at `/_agent/ops/{name}`.
pub const Descriptor = struct { name: []const u8, json: []const u8 };

/// Discovery documents the host serves verbatim. Built by the framework from its op
/// declarations (bifrost: `bifrost.contract.build`).
pub const Docs = struct {
    info: Info = .{},
    /// `[descriptor, ...]`.
    ops_index: []const u8 = "[]",
    descriptors: []const Descriptor = &.{},
    openapi: []const u8 = "{}",
    llms: []const u8 = "",
    agent_card: []const u8 = "{}",
    /// JSON array of MCP tools, one per operation, in the same order as the routes.
    mcp_tools: []const u8 = "[]",
};

const default_in_doubt_ns = 10 * std.time.ns_per_min;

pub const ServeOptions = struct {
    /// Optional public files below a URL prefix, or at `/`.
    site: ?Site = null,
    /// IPv4 or IPv6 literal to bind.
    address: []const u8 = "127.0.0.1",
    port: u16 = 8080,
    db_path: []const u8 = "app.sqlite",
    /// The HTTP transport: `.httpz` (default) or `.std_io`, which runs under a
    /// simulated `Io` such as norn (see `IoTransport`).
    transport: TransportKind = .httpz,
    /// Set by the conformance suite; never in production.
    auto_approve: bool = false,
    /// Operations that still wait for a human when `auto_approve` is on, e.g. the
    /// reference app's `invoice.delete`, so a suite can test a pending approval.
    auto_approve_except: []const []const u8 = &.{},
    info: Info = .{},
    /// Browser origins allowed to call `/mcp` besides localhost ones (MCP requires
    /// Origin validation against DNS rebinding), e.g. "https://app.example.com".
    allowed_origins: []const []const u8 = &.{},
    /// Cost units each caller may spend per window; null: unlimited.
    cost_budget: ?CostBudget = null,
    /// Who a caller is for `cost_budget`; null: the peer's IP address. Set it behind a
    /// reverse proxy or when callers authenticate (see `callers`).
    caller_of: ?CallerFn = null,
    /// How operations reach outside services (`Tx.external`); null: they cannot.
    externals: ?Externals = null,
    /// Cross-origin calls from browsers and app WebViews (CORS); null: none allowed.
    cors: ?Cors = null,
    /// The live channel (a WebSocket per client, `Tx.notify`); null: not served.
    live: ?live_mod.Options = null,
    /// The largest request body accepted (413 `payload_too_large` above it). A REST
    /// binding may set a smaller one (`rest.Binding.max_body`).
    max_body: usize = 1 << 20,
    /// Peers (IP literals) trusted to say who the client is in `X-Forwarded-For` (its
    /// last hop), e.g. a reverse proxy on the same machine. Ops see the result as the
    /// call context's `client_ip`.
    trusted_proxies: []const []const u8 = &.{ "127.0.0.1", "::1" },
    /// Request headers (lowercase) handed to ops that ask for the call context
    /// (`Route.context.request`), e.g. a proxy's `cf-ipcountry`.
    context_headers: []const []const u8 = &.{},
    /// App tasks: long-running work outside any call (a feed from an outside source),
    /// started with the server, restarted after a backoff when one fails, and stopped
    /// on shutdown (`Task`, docs/feeds.md).
    tasks: []const Task = &.{},
    /// Set it to stop the server: it stops accepting, closes live connections with
    /// 1001 and gives tasks `shutdown_grace_ns` to return. `bf.run` sets one from
    /// SIGINT/SIGTERM. Null: the server runs until canceled.
    shutdown: ?*Shutdown = null,
    /// How long tasks get to return by themselves on shutdown before they are canceled.
    shutdown_grace_ns: i64 = 5 * std.time.ns_per_s,
    /// Tables kept in memory (`Store.markMemory`): never on disk, empty after a
    /// restart. bifrost apps declare `durability = .memory` on the record type instead.
    memory_tables: []const []const u8 = &.{},
    /// Indexes of tables (`Store.declareIndexes`), created in the background after the
    /// start. bifrost apps declare `indexes` on the record type instead.
    indexes: []const queries.TableIndexes = &.{},
    /// Changes to stored records, oldest first (`bf.migration`). The ones the database
    /// lacks are applied before the server answers anything; if one fails, nothing
    /// changed and the server does not start (`error.MigrationRefused`).
    migrations: []const migrate.Migration = &.{},
    /// Serve metrics for Prometheus (`metrics.zig` lists them), e.g.
    /// `.{ .token = "..." }`; null: not served.
    metrics: ?metrics.Options = null,
    /// Which calls keep a trace (`TraceMode`); `Route.trace` overrides it per op.
    trace: TraceMode = .all,
    /// How unbound paths are answered (`NotFound`).
    not_found: NotFound = .agent,
    /// How long the server remembers a call after it ended (`default_retry_window_ns`,
    /// 30 days): a retry with its Idempotency-Key gets the stored answer, and its job
    /// or approval can be read. After that the same key makes a new call. 0: forever,
    /// and the database keeps growing.
    retry_window_ns: i64 = default_retry_window_ns,
    /// Answer a call only once its writes are on the disk. False is faster on a slow disk,
    /// but a power loss or a crash of the system can then undo the last calls after they
    /// were answered; a crash of the server alone never does.
    durable_writes: bool = true,
    /// With `durable_writes`: calls that write at the same time share one disk sync, which
    /// happens after they let go of the store lock. A call is still answered only once its
    /// writes are on the disk, but another that reads (or a live notice) can show them a
    /// moment earlier, and a power loss in that moment undoes them. False: one sync per
    /// write, one after another, and nobody sees a write before it is safe.
    group_commit: bool = true,
    /// Database connections for ops that only read, so they run beside other calls and
    /// each other instead of taking turns; as many as run at once. 0: they take turns.
    readers: u8 = 4,
    /// When a server dies while a call waits for an outside service, how long after the next
    /// start the records the call uses wait for it to be sent again. Until then other calls
    /// that change them, or go outside on their account, get 503 `records_in_doubt`.
    in_doubt_ns: i64 = default_in_doubt_ns,
    /// The most bytes of records a call's replay record (`/_agent/trace/{id}/replay`) may
    /// hold. A call that read more keeps its trace, without a replay record: saving one of
    /// many megabytes holds up every other call.
    max_replay: usize = App.default_max_replay,
};

/// The live channel (`ServeOptions.live`, `Tx.notify`).
pub const live = live_mod;
const live_mod = @import("live.zig");
const claims_mod = @import("claims.zig");
pub const migrate = @import("migrate.zig");
pub const metrics = @import("metrics.zig");
pub const ServerLock = @import("lock.zig").ServerLock;

/// The answer to a cursor `Tx.select` cannot use: the caller's mistake.
pub fn invalidCursor() Problem {
    var p = Problem.framework(400, "invalid_input", "Invalid cursor");
    p.path = "/cursor";
    p.detail = "not a next_cursor of this list in this order; leave it out to start from the first page";
    return p;
}

/// Queries and indexes (`Tx.select`, `Store.declareIndexes`).
pub const queries = @import("query.zig");

/// Who may call a route: anyone (`none`, the default), anyone with the caller known
/// when a credential comes with the call (`optional`), or only callers with a valid
/// credential (`required`; others get 401 `unauthorized`). Credentials are bearer
/// tokens issued by `Tx.issueCredential`, sent as `Authorization: Bearer <token>`.
pub const Auth = enum { none, optional, required };

/// What an op is told about the request besides its input (`Route.context`).
pub const Context = struct {
    /// The client's address and the configured headers (`ServeOptions.context_headers`).
    request: bool = false,
    /// Live connections open and subjects active in the last 24 hours.
    presence: bool = false,
};

/// The member of an op's input JSON under which the host passes the caller's subject
/// (a string, or null), for routes with `auth` other than `none`. Clients may not send it.
pub const caller_member = "_caller";
/// The member under which the host passes the request context (`Route.context`):
/// `{"peer", "client_ip", "headers", "online", "active_day"}`. Clients may not send it.
/// It is the input's last member and is left out of the idempotency hash, so a retry
/// from another address still replays.
pub const request_member = "_request";

/// Which browser origins may call the app from another origin (CORS), e.g. a
/// Capacitor app's `capacitor://localhost`. A request with an allowed `Origin` gets
/// `Access-Control-Allow-Origin` on every answer; a preflight (`OPTIONS` with
/// `Access-Control-Request-Method`) answers 204 with the methods and headers allowed.
pub const Cors = struct {
    /// Exact origins, or `"*"` for any (then the answer says `*`).
    origins: []const []const u8 = &.{"*"},
    methods: []const u8 = "GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS",
    /// Request headers a cross-origin call may send.
    headers: []const u8 = "Authorization, Content-Type, Idempotency-Key, X-Agent-Budget, Accept",
    /// Response headers its script may read.
    expose: []const u8 = "X-Trace-Id, Location, Link, Idempotent-Replayed, Retry-After, X-Cost-Units, X-Cost-Remaining, X-Truncated",
    /// Seconds a preflight answer may be cached.
    max_age: u32 = 600,

    /// The `Access-Control-Allow-Origin` value for `origin`, or null when not allowed.
    pub fn allow(c: Cors, origin: []const u8) ?[]const u8 {
        for (c.origins) |o| {
            if (std.mem.eql(u8, o, "*")) return "*";
            if (std.mem.eql(u8, o, origin)) return origin;
        }
        return null;
    }
};

/// One call to an outside service, as `Externals.call` receives it.
pub const ExternalRequest = struct {
    io: std.Io,
    /// The call's arena: allocate the response from it.
    arena: std.mem.Allocator,
    /// The service's name, e.g. `payments.charge`.
    service: []const u8,
    /// The request as JSON.
    request: []const u8,
    /// An idempotency key for the service, the same whenever this call is retried
    /// (derived from the op, its Idempotency-Key and the call's position).
    key: []const u8,
};

/// The app's outside services: `call` performs one call and returns the response JSON.
/// It runs in `.live` mode only, inside the call's transaction and the store lock; an
/// error fails the operation with 500 `internal` (retryable) and rolls it back.
pub const Externals = struct {
    ctx: ?*const anyopaque = null,
    call: *const fn (ctx: ?*const anyopaque, req: ExternalRequest) anyerror![]const u8,
};

const store_mod = @import("store.zig");
/// REST bindings: plain HTTP routes into ops (`Route.http`, docs/rest-bindings.md).
pub const rest = @import("rest.zig");
const mcp = @import("mcp.zig");
/// A simulated, deterministic `std.Io` for tests: see `sim.zig`.
pub const Sim = @import("sim.zig").Sim;
/// The SQLite-backed record store, plans and idempotency records.
pub const Store = store_mod.Store;
/// The store as one operation call sees it; see `Call.tx`.
pub const Tx = store_mod.Tx;

/// How long a plan's commit token stays valid.
pub const plan_ttl_ns: i64 = 5 * std.time.ns_per_min;

/// A transport-neutral HTTP request. Slices are owned by the transport and live for
/// the request.
pub const Request = struct {
    method: Method,
    /// Path without the query string, e.g. `/op/invoice.create`.
    path: []const u8,
    /// Raw query string without `?`, e.g. `mode=plan`.
    query: []const u8 = "",
    body: []const u8 = "",
    idempotency_key: ?[]const u8 = null,
    /// The `Origin` header, if any.
    origin: ?[]const u8 = null,
    /// `X-Agent-Budget`: the approximate number of tokens the caller wants a response
    /// to stay under (contract section 7); null when absent or not a number.
    budget: ?usize = null,
    /// The `Accept` header asks for `text/event-stream` (a job's status as server-sent
    /// events, contract 2.1).
    event_stream: bool = false,
    /// Who is calling, for cost budgets (`App.cost_budget`): the transport sets the peer's
    /// IP address, and `App.caller_of`, when set, replaces it. Calls without one share
    /// the budget of caller "-".
    caller: ?[]const u8 = null,
    /// The request's headers, for `App.caller_of`; null when the transport offers none.
    headers: ?Headers = null,
    /// Set by `App.handle`: the subject of the credential sent (`Authorization: Bearer`).
    subject: ?[]const u8 = null,
    /// Set by `App.handle`: a credential was sent but is unknown or revoked.
    credential_refused: bool = false,
    /// Set by `App.handle`: the transport's peer address (`caller` before `caller_of`).
    peer: ?[]const u8 = null,

    pub const Method = enum { GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, other };
};

/// Header lookup a transport hands to `App.caller_of`: `get(ctx, name)` returns the
/// value of header `name` (lowercase, e.g. "authorization"), or null.
pub const Headers = struct {
    ctx: *const anyopaque,
    get: *const fn (ctx: *const anyopaque, name: []const u8) ?[]const u8,
};

/// What `App.caller_of` sees of one request.
pub const CallerSource = struct {
    /// For text the answer allocates; it lives as long as the request.
    arena: std.mem.Allocator,
    /// The peer's IP address without its port, as the transport saw it.
    peer: ?[]const u8,
    headers: ?Headers = null,

    /// The value of header `name` (lowercase), trimmed; null when absent or empty.
    pub fn header(s: CallerSource, name: []const u8) ?[]const u8 {
        const h = s.headers orelse return null;
        const v = std.mem.trim(u8, h.get(h.ctx, name) orelse return null, " \t");
        return if (v.len == 0) null else v;
    }
};

/// Decides who a request is for cost budgets (contract 3.1 leaves that to the server).
/// The answer names the budget the call spends from; null puts the call in the shared
/// budget "-". Ready-made ones are in `callers`.
pub const CallerFn = *const fn (CallerSource) ?[]const u8;

/// Ready-made `CallerFn`s for `ServeOptions.caller_of`. Each answer carries a prefix
/// (`ip:`, `id:`, `cred:`) so one kind of identity cannot spend another's budget.
pub const callers = struct {
    /// The peer's IP address: the default when `caller_of` is null (then without the
    /// `ip:` prefix). Wrong behind a reverse proxy, where every call has the proxy's
    /// address; see `forwardedFor`.
    pub fn peer(s: CallerSource) ?[]const u8 {
        return prefixed(s.arena, "ip:", s.peer orelse return null);
    }

    /// The value of header `name` (lowercase, e.g. "x-agent-id"), or the peer address
    /// when absent. Any client can send any value, so use it only behind a gateway that
    /// authenticates callers and sets the header itself.
    pub fn header(comptime name: []const u8) CallerFn {
        return struct {
            fn f(s: CallerSource) ?[]const u8 {
                const v = s.header(name) orelse return peer(s);
                return prefixed(s.arena, "id:", v);
            }
        }.f;
    }

    /// A hash of the `Authorization` header (16 hex digits of its SHA-256), or the peer
    /// address when absent: each credential gets its own budget, and the credential
    /// itself is never stored.
    pub fn credential(s: CallerSource) ?[]const u8 {
        const v = s.header("authorization") orelse return peer(s);
        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(v, &digest, .{});
        const hex = std.fmt.bytesToHex(digest[0..8], .lower);
        return prefixed(s.arena, "cred:", &hex);
    }

    /// Behind reverse proxies at the addresses in `trusted`: the client address from
    /// `X-Forwarded-For`, read right to left past trusted entries. A request that did
    /// not come from a trusted proxy is charged to its peer address, so clients cannot
    /// pick a budget by sending the header themselves.
    pub fn forwardedFor(comptime trusted: []const []const u8) CallerFn {
        return struct {
            fn isTrusted(addr: []const u8) bool {
                for (trusted) |t| if (std.mem.eql(u8, t, addr)) return true;
                return false;
            }
            fn f(s: CallerSource) ?[]const u8 {
                const p = s.peer orelse return null;
                if (!isTrusted(p)) return peer(s);
                const xff = s.header("x-forwarded-for") orelse return peer(s);
                var it = std.mem.splitBackwardsScalar(u8, xff, ',');
                var last: ?[]const u8 = null;
                while (it.next()) |raw| {
                    const addr = std.mem.trim(u8, raw, " \t");
                    if (addr.len == 0) continue;
                    last = addr;
                    if (!isTrusted(addr)) break;
                }
                return prefixed(s.arena, "ip:", last orelse p);
            }
        }.f;
    }

    fn prefixed(arena: std.mem.Allocator, prefix: []const u8, v: []const u8) ?[]const u8 {
        return std.mem.concat(arena, u8, &.{ prefix, v }) catch null;
    }
};

/// A transport-neutral HTTP response; `body` is JSON allocated from the request arena.
pub const Response = struct {
    status: u16,
    body: []const u8,
    content_type: []const u8 = "application/json",
    /// Set when this is a stored response replayed for a repeated Idempotency-Key; the
    /// transport sends `Idempotent-Replayed: true`.
    replayed: bool = false,
    /// Sent as the `Mcp-Session-Id` header (MCP `initialize`).
    mcp_session: ?[]const u8 = null,
    /// Set (with an empty `body`) when the answer is the job with this id as server-sent
    /// events: the transport sends the headers and then calls `App.streamJob`.
    job_stream: ?[]const u8 = null,
    /// More headers the transport sends verbatim (REST routes: `Location`, `Link`,
    /// `X-Trace-Id`, `Allow`, `Retry-After`, ...).
    headers: []const Header = &.{},
    /// Set (status 101, empty body) when the request opens the live channel: the
    /// transport upgrades it to a WebSocket and joins `App.hub` as this subject ("" for
    /// an anonymous connection).
    live: ?[]const u8 = null,
    /// With `live`: the upgrade's query string, the input of `live.Options.on_connect`.
    live_query: []const u8 = "",
};

/// One response header.
pub const Header = struct { name: []const u8, value: []const u8 };

/// One help hint in a problem: an operation that can fix the error, and why.
pub const Next = struct { op: []const u8, why: []const u8 };

/// A failure, rendered as the envelope's `error` member (RFC 9457 plus extensions).
pub const Problem = struct {
    status: u16,
    /// snake_case code, e.g. `customer_not_found` or `invalid_input`.
    code: []const u8,
    /// URN naming the error, e.g. `urn:op:invoice.create:customer_not_found`.
    type: []const u8,
    title: []const u8,
    detail: ?[]const u8 = null,
    /// JSON Pointer of the offending input field, when known.
    path: ?[]const u8 = null,
    retryable: bool = false,
    next: []const Next = &.{},
    /// Seconds to wait before retrying (429 `budget_exceeded`).
    retry_after: ?u32 = null,

    /// A contract-level (not operation-specific) problem.
    pub fn framework(status: u16, comptime code: []const u8, title: []const u8) Problem {
        return .{ .status = status, .code = code, .type = "urn:agent-contract:" ++ code, .title = title };
    }
};

/// What one operation call produced.
pub const Outcome = union(enum) {
    /// `data` is the operation's output, already serialised as JSON. `next_cursor`, for
    /// a list with more items, goes in the envelope (contract section 7); the caller
    /// passes it back as the op's `cursor` input.
    ok: struct { data: []const u8, next_cursor: ?[]const u8 = null },
    err: Problem,
};

/// Everything an operation adapter receives for one call.
pub const Call = struct {
    arena: std.mem.Allocator,
    mode: Mode,
    /// Raw request body; the adapter decodes it against the operation's input schema.
    body: []const u8,
    idempotency_key: ?[]const u8,
    /// The call's clock reading (Unix nanoseconds). Handlers that need the time use this,
    /// not the system clock: it is recorded in the replay record and reused on replay.
    now_ns: i64 = 0,
    /// Set when the host only needs the input checked (a job's start, contract 2.1):
    /// decode `body` and return `.ok` (any data) or the input's `Problem`, without running
    /// the handler. An adapter that ignores this runs the handler, which is harmless but
    /// slower: the host discards the writes of such a call.
    validate_only: bool = false,
    /// Reads and writes for this call. Writes are applied in `.live` mode and only
    /// recorded in `.plan` mode; either way the host commits or discards them.
    tx: *Tx,
};

/// One routable operation. `call` must not fail: every error becomes a `Problem`.
pub const Route = struct {
    name: []const u8,
    call: *const fn (*const Call) Outcome,
    /// Calls without a non-empty `Idempotency-Key` header get 428 before `call` runs.
    idempotency_key_required: bool = false,
    /// The op's `money`/`irreversible` effects. Non-empty: a live call or a commit waits
    /// for a human (202 `approval_required`) unless `App.auto_approve` is set.
    /// Such ops must also set `idempotency_key_required`.
    gated_effects: []const EffectKind = &.{},
    /// The op changes nothing and calls nothing outside. Its live calls may run beside
    /// others, on a connection of their own (`ServeOptions.readers`), so `call` must be
    /// safe to run on several threads at once. One that writes all the same is run again
    /// with the store lock.
    reads_only: bool = false,
    /// The op runs in the background (contract 2.1): a live call or a commit answers 202
    /// `job_started` with a `job` URL once its input is valid, and `App.runJobs` runs it.
    job: bool = false,
    /// Cost units one call spends from the caller's budget (the op's declared `cost`;
    /// 0 is free). Published in the envelope as `cost: {units, remaining}`.
    cost: u32 = 0,
    /// A plain HTTP route into the op besides `POST /op/{name}` (`rest.Binding`); null
    /// for none. Check it with `rest.check`, and the table with `rest.duplicate`.
    http: ?rest.Binding = null,
    /// Who may call it (`Auth`). Not `none`: the caller's subject reaches the op as the
    /// input's `_caller` member, and idempotency keys are per subject.
    auth: Auth = .none,
    /// The request context the op gets as the input's `_request` member.
    context: Context = .{},
    /// Which of its calls keep a trace; null: `App.trace`.
    trace: ?TraceMode = null,
    /// A live-channel command (`live.Options.commands`, `on_connect`): read-only, run
    /// for a client frame with the connection at hand (`Tx.subscribe`, `Tx.reply`).
    /// Not served at `/op`, over MCP or REST.
    live: bool = false,
    /// The server itself calls the op with input `{}` once in each interval of this many
    /// nanoseconds, counted from 1970 (`App.runSchedules`); null for never. No client can
    /// call such an op. `call` must accept `{}`.
    every_ns: ?i64 = null,

    /// No client can call it at `/op`, over MCP or REST.
    pub fn internal(r: Route) bool {
        return r.live or r.every_ns != null;
    }
};

/// How far a scheduled op got (`App.runSchedules`). Kept in memory: after a restart the
/// interval under way is tried again, and its key finds what the last server did.
pub const Scheduled = struct {
    /// The start of the last interval whose call ended, in nanoseconds since 1970.
    done: i64 = std.math.minInt(i64),
    /// The interval whose call failed and is to be tried again, not before `retry_at`.
    failing: i64 = std.math.minInt(i64),
    retry_at: i64 = 0,
    wait_ns: i64 = 0,

    pub const first_retry_ns: i64 = std.time.ns_per_s;
    pub const last_retry_ns: i64 = std.time.ns_per_min;
};

/// A cost budget (contract sections 3 and 4): each caller (`Request.caller`) may spend
/// `units` cost units per window of `window_ns`, counted from its first charged call.
/// A call whose op costs more than what is left answers 429 `budget_exceeded` with
/// `retry_after`, the seconds until the window ends.
pub const CostBudget = struct {
    units: u32,
    window_ns: i64 = std.time.ns_per_hour,
};

/// How often the transport's worker looks for queued jobs, and how often a job's event
/// stream looks for a change.
pub const job_poll_ns: i64 = 50 * std.time.ns_per_ms;

/// How often the worker looks for calls to forget (`App.prune`).
pub const prune_every_ns: i64 = 10 * std.time.ns_per_min;

/// See `ServeOptions.retry_window_ns`.
pub const default_retry_window_ns: i64 = 30 * std.time.ns_per_day;

/// The worker both transports start: runs queued jobs, then waits `job_poll_ns`, and
/// forgets old calls at the start and every `prune_every_ns`, until canceled.
pub fn runWorker(io: std.Io, gpa: std.mem.Allocator, app: *const App) std.Io.Cancelable!void {
    var next_prune = std.Io.Clock.awake.now(io).nanoseconds;
    while (true) {
        _ = app.runJobs(gpa) catch |err| log.err("running jobs failed: {s}", .{@errorName(err)});
        if (app.store.stopping.load(.acquire)) return error.Canceled;
        if (app.store.index_work.load(.acquire)) app.buildIndexes(gpa) catch |err| log.err("building an index failed, its queries scan: {s}", .{@errorName(err)});
        const now = std.Io.Clock.awake.now(io).nanoseconds;
        if (now >= next_prune) {
            const more = app.prune() catch |err| blk: {
                log.err("forgetting old calls failed: {s}", .{@errorName(err)});
                break :blk false;
            };
            // With more to do, requests get the lock in between.
            if (!more) next_prune = now + prune_every_ns;
        }
        try io.sleep(.fromNanoseconds(job_poll_ns), .awake);
    }
}

/// How long a pending approval waits for a human before it expires.
pub const approval_ttl_ns: i64 = 24 * std.time.ns_per_hour;

/// The host application: a route table plus the services handlers reach through `Ctx`.
pub const App = struct {
    /// See ServeOptions.site.
    site: ?Site = null,
    io: std.Io,
    routes: []const Route,
    store: *Store,
    docs: Docs = .{},
    allowed_origins: []const []const u8 = &.{},
    /// Run gated ops (`Route.gated_effects`) without asking a human. Conformance
    /// testing only (`AGENT_CONTRACT_AUTO_APPROVE=1`), never in production.
    auto_approve: bool = false,
    /// Gated ops that wait for a human even when `auto_approve` is set.
    auto_approve_except: []const []const u8 = &.{},
    /// Cost budget per caller; null means calls are not limited (the envelope still
    /// reports the `units` of ops with a cost).
    cost_budget: ?CostBudget = null,
    /// Who a caller is for `cost_budget` (`Request.caller` when null).
    caller_of: ?CallerFn = null,
    /// Hold the store lock while outside services answer, as before 0.10. For a process
    /// beside the server (`<app> call`): the server cannot see its claims,
    /// but the database lock it then keeps stops the server's writes.
    hold_lock: bool = false,
    /// Counts calls when set; served at `metrics_options.path`. `serve` sets both.
    metrics: ?*metrics.Metrics = null,
    metrics_options: metrics.Options = .{},
    /// Outside services reachable through `Tx.external`.
    externals: ?Externals = null,
    /// Cross-origin calls allowed (`Cors`); null: no CORS headers are sent.
    cors: ?Cors = null,
    /// The live channel's connections; null when it is not served.
    hub: ?*live_mod.Hub = null,
    /// The live channel's path and options; null when it is not served.
    live: ?live_mod.Options = null,
    /// The largest request body accepted (`ServeOptions.max_body`).
    max_body: usize = 1 << 20,
    /// See `ServeOptions.trusted_proxies`.
    trusted_proxies: []const []const u8 = &.{ "127.0.0.1", "::1" },
    /// See `ServeOptions.context_headers`.
    context_headers: []const []const u8 = &.{},
    /// See `ServeOptions.trace`.
    trace: TraceMode = .all,
    /// See `ServeOptions.not_found`.
    not_found: NotFound = .agent,
    /// See `ServeOptions.retry_window_ns`.
    retry_window_ns: i64 = default_retry_window_ns,
    /// See `ServeOptions.in_doubt_ns`.
    in_doubt_ns: i64 = default_in_doubt_ns,
    /// See `ServeOptions.max_replay`.
    max_replay: usize = default_max_replay,

    pub const default_max_replay = 1 << 20;

    /// The most a transport reads of a body: `max_body`, or more when a REST binding
    /// takes more (`rest.Binding.max_body`); each route then checks its own limit.
    pub fn readLimit(app: *const App) usize {
        var n = app.max_body;
        for (app.routes) |r| if (r.http) |b| if (b.max_body) |m| {
            n = @max(n, m);
        };
        return n;
    }

    /// Answer one request. Never fails: an internal failure becomes a 500 envelope.
    pub fn handle(app: *const App, arena: std.mem.Allocator, req: Request) Response {
        const res = app.handleCors(arena, req);
        if (app.metrics) |m| m.answered(app.io, res.status);
        return res;
    }

    fn handleCors(app: *const App, arena: std.mem.Allocator, req: Request) Response {
        const allowed: ?[]const u8 = if (app.cors) |c| (if (req.origin) |o| c.allow(o) else null) else null;
        if (allowed) |origin| if (req.method == .OPTIONS and headerOf(req, "access-control-request-method") != null)
            return preflight(arena, app.cors.?, origin) catch Response{ .status = 500, .body = oom_body };
        const res = app.answer(arena, req);
        const origin = allowed orelse return res;
        return withCors(arena, res, app.cors.?, origin) catch res;
    }

    fn answer(app: *const App, arena: std.mem.Allocator, req: Request) Response {
        var trace_buf: [trace_len]u8 = undefined;
        const trace = app.newTraceId(&trace_buf);
        // Before the credential: neither needs one, and both must answer when calls fail.
        if (req.method == .GET) {
            if (std.mem.eql(u8, req.path, health_path)) return app.health();
            if (app.metrics) |m| if (std.mem.eql(u8, req.path, app.metrics_options.path))
                return app.metricsPage(arena, req, m, trace) catch Response{ .status = 500, .body = oom_body };
        }
        var who = req;
        who.peer = req.caller;
        if (app.caller_of) |f| who.caller = f(.{ .arena = arena, .peer = req.caller, .headers = req.headers });
        // Not a 401: the token may be good, and a client would throw it away.
        app.authenticate(arena, &who) catch |err| {
            log.warn("credential lookup failed: {s}", .{@errorName(err)});
            var p = Problem.framework(500, "internal", "Internal error");
            p.detail = "the credential could not be checked; try again";
            p.retryable = true;
            return problemResponse(arena, trace, p) catch Response{ .status = 500, .body = oom_body };
        };
        if (app.live) |l| if (std.mem.eql(u8, req.path, l.path)) return app.openLive(arena, who, l, trace) catch Response{ .status = 500, .body = oom_body };
        return app.route(arena, who, trace) catch |err| {
            var p = Problem.framework(500, "internal", "Internal error");
            p.detail = @errorName(err);
            p.retryable = true;
            return problemResponse(arena, trace, p) catch Response{ .status = 500, .body = oom_body };
        };
    }

    /// For load balancers and process managers: 200 when a call could use the database now,
    /// else 503. Waits for the store lock like a call.
    pub const health_path = "/_agent/health";

    fn health(app: *const App) Response {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        app.store.begin() catch return .{ .status = 503, .body = "{\"status\":\"unavailable\"}" };
        app.store.rollback();
        if (app.store.flusher.failed.load(.acquire)) return .{ .status = 503, .body = "{\"status\":\"unavailable\"}" };
        return .{ .status = 200, .body = "{\"status\":\"ok\"}" };
    }

    fn metricsPage(app: *const App, arena: std.mem.Allocator, req: Request, m: *metrics.Metrics, trace: []const u8) !Response {
        if (!app.metrics_options.allows(headerOf(req, "authorization"))) {
            var p = Problem.framework(401, "unauthorized", "Metrics need their token");
            p.detail = "send Authorization: Bearer <the token the server was given for metrics>";
            return problemResponse(arena, trace, p);
        }
        const state = blk: {
            app.store.mutex.lockUncancelable(app.io);
            defer app.store.mutex.unlock(app.io);
            break :blk try metrics.State.read(app.store, app.nowNs());
        };
        var aw: std.Io.Writer.Allocating = .init(arena);
        try m.write(app.io, &aw.writer, state, if (app.hub) |h| h.online() else null);
        return .{ .status = 200, .body = aw.written(), .content_type = "text/plain; version=0.0.4; charset=utf-8" };
    }

    /// Take the store lock for a call, counting the wait.
    fn lockForCall(app: *const App) void {
        const m = app.metrics orelse return app.store.mutex.lockUncancelable(app.io);
        const from = std.Io.Clock.awake.now(app.io).nanoseconds;
        app.store.mutex.lockUncancelable(app.io);
        const now = std.Io.Clock.awake.now(app.io).nanoseconds;
        m.held_from = now;
        m.waited(app.io, now - from);
    }

    fn unlockAfterCall(app: *const App) void {
        _ = app.stopHold();
        app.store.mutex.unlock(app.io);
    }

    /// The call is about to let go of the store lock: measure how long it held it.
    /// Returns whether it was being measured, for `goOn` when it has the lock again.
    fn stopHold(app: *const App) bool {
        const m = app.metrics orelse return false;
        const from = m.held_from orelse return false;
        m.held_from = null;
        m.held(app.io, std.Io.Clock.awake.now(app.io).nanoseconds - from);
        return true;
    }

    fn goOn(app: *const App, measured: bool) void {
        if (measured) app.metrics.?.held_from = std.Io.Clock.awake.now(app.io).nanoseconds;
    }

    /// `Claims.wait`, which lets go of the store lock while it waits.
    fn waitForClaim(app: *const App, holder: *claims_mod.Holder, item: claims_mod.Item) error{ Deadlock, InDoubt }!void {
        while (app.store.claims.conflict(holder, item)) |other| {
            if (other.until_ns) |until| {
                if (app.nowNs() < until) return error.InDoubt;
                // Its call was not sent again in time. `Store.prune` deletes the row.
                app.store.claims.release(app.io, other);
                continue;
            }
            const measured = app.stopHold();
            defer app.goOn(measured);
            app.store.claims.wait(app.io, &app.store.mutex, holder, item) catch |err| switch (err) {
                error.InDoubt => continue,
                error.Deadlock => return error.Deadlock,
            };
        }
    }

    /// The answer of a call that `waitForClaim` refused.
    fn refusedClaim(app: *const App, arena: std.mem.Allocator, trace: []const u8, err: error{ Deadlock, InDoubt }, holder: *const claims_mod.Holder, item: claims_mod.Item) !Response {
        if (err == error.Deadlock) return problemResponse(arena, trace, deadlocked());
        var p = Problem.framework(503, "records_in_doubt", "An unfinished call holds these records");
        p.detail = "another call that uses them is waiting for an outside service, or was when the server died, and the service may have acted; nothing was applied. A call cut off that way finishes when its caller sends it again with its Idempotency-Key; retry this one after retry_after seconds with yours";
        p.retryable = true;
        const until = if (app.store.claims.conflict(holder, item)) |h| h.until_ns orelse 0 else 0;
        p.retry_after = @intCast(std.math.clamp(@divFloor(until - app.nowNs(), std.time.ns_per_s) + 1, 1, 30));
        return problemResponse(arena, trace, p);
    }

    /// Resolve the credential a request carries (`Authorization: Bearer <token>`, or
    /// `?token=` on the live channel, where a browser cannot set headers).
    fn authenticate(app: *const App, arena: std.mem.Allocator, req: *Request) !void {
        var token: ?[]const u8 = null;
        if (headerOf(req.*, "authorization")) |h| {
            if (std.ascii.startsWithIgnoreCase(h, "bearer ")) token = std.mem.trim(u8, h["bearer ".len..], " ");
        }
        if (token == null) if (app.live) |l| if (std.mem.eql(u8, req.path, l.path)) {
            token = try queryParam(arena, req.query, "token");
        };
        const t = token orelse return;
        if (t.len == 0) return;
        const now = app.nowNs();
        // Without the store lock when a reader is free.
        const found = if (app.store.tryReader(app.io)) |r| found: {
            defer app.store.releaseReader(app.io, r);
            break :found try r.credential(arena, t);
        } else found: {
            app.store.mutex.lockUncancelable(app.io);
            defer app.store.mutex.unlock(app.io);
            break :found try app.store.credential(arena, t);
        };
        req.credential_refused = found == null;
        const c = found orelse return;
        req.subject = c.subject;
        if (!Store.seenIsOld(c, now)) return;
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        try app.store.sawCredential(c, now);
    }

    /// The live channel's handshake: 401 without a valid credential (when it needs
    /// one), 426 for a request that is not a WebSocket upgrade, else 101 for the
    /// transport to upgrade.
    fn openLive(app: *const App, arena: std.mem.Allocator, req: Request, l: live_mod.Options, trace: []const u8) !Response {
        if (l.auth and req.subject == null) return problemResponse(arena, trace, unauthorized(req));
        if (l.max_connections > 0) if (app.hub) |h| if (h.online() >= l.max_connections) {
            var p = Problem.framework(503, "live_full", "The live channel is full");
            p.detail = try std.fmt.allocPrint(arena, "{d} connections are open; try again later", .{l.max_connections});
            p.retryable = true;
            return problemResponse(arena, trace, p);
        };
        const upgrade = headerOf(req, "upgrade") orelse "";
        if (req.method != .GET or !std.ascii.eqlIgnoreCase(upgrade, "websocket")) {
            var p = Problem.framework(426, "upgrade_required", "The live channel is a WebSocket");
            p.detail = try std.fmt.allocPrint(arena, "open {s} as a WebSocket", .{l.path});
            return problemResponse(arena, trace, p);
        }
        return .{ .status = 101, .body = "", .live = req.subject orelse "", .live_query = req.query };
    }

    /// Hand a committed call's messages to the live channel.
    fn deliver(app: *const App, notices: []const store_mod.Notice) void {
        const hub = app.hub orelse return;
        for (notices) |n| {
            if (n.revoked) hub.closeSubject(n.to.?, 1008) else if (n.by_topic) hub.publishTopic(n.topic, n.key, n.message) else hub.publish(n.to, n.message);
        }
    }

    /// `subject`'s credentials went while its connection was opening: after the one it
    /// sent was accepted, before `deliver` could find the connection.
    fn wasRevoked(app: *const App, subject: []const u8) bool {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        return !(app.store.hasCredentials(subject) catch return true);
    }

    /// A live connection opened (the transport joined it to the hub): run
    /// `live.Options.on_connect`, if any, with the query's parameters as input.
    pub fn liveOpened(app: *const App, gpa: std.mem.Allocator, conn: *live_mod.Hub.Conn, subject: []const u8, query: []const u8) void {
        const l = app.live orelse return;
        if (subject.len > 0 and app.wasRevoked(subject)) return if (app.hub) |h| h.close(conn, 1008);
        const op = l.on_connect orelse return;
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        var o: std.json.ObjectMap = .empty;
        var it = std.mem.splitScalar(u8, query, '&');
        while (it.next()) |pair| {
            if (pair.len == 0) continue;
            const eq = std.mem.indexOfScalar(u8, pair, '=');
            const k = rest.percentDecode(arena, if (eq) |i| pair[0..i] else pair) catch continue;
            if (std.mem.eql(u8, k, "token")) continue;
            const v = rest.percentDecode(arena, if (eq) |i| pair[i + 1 ..] else "") catch continue;
            o.put(arena, k, .{ .string = v }) catch return;
        }
        const body = std.json.Stringify.valueAlloc(arena, std.json.Value{ .object = o }, .{}) catch return;
        app.runCommand(arena, conn, subject, op, body);
    }

    /// A client's text frame on the live channel: `{"op": "<command>", ...}` runs the
    /// command's op (`live.Options.commands`) with the rest of the frame as its input.
    /// A frame over `max_message` closes the connection with 1009; one that is not a
    /// known command, or a command that fails, is answered
    /// `{"type":"error","error":"...","code":"..."}`.
    pub fn liveCommand(app: *const App, gpa: std.mem.Allocator, conn: *live_mod.Hub.Conn, subject: []const u8, frame: []const u8) void {
        const l = app.live orelse return;
        const hub = app.hub orelse return;
        if (frame.len > l.max_message) return hub.close(conn, 1009);
        if (l.commands.len == 0) return;
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        const bad = "{\"type\":\"error\",\"code\":\"invalid_command\",\"error\":\"send a JSON object {\\\"op\\\": \\\"<command>\\\", ...}\"}";
        var v = std.json.parseFromSliceLeaky(std.json.Value, arena, frame, .{}) catch return hub.reply(conn, bad);
        if (v != .object) return hub.reply(conn, bad);
        const name = v.object.get("op") orelse return hub.reply(conn, bad);
        if (name != .string) return hub.reply(conn, bad);
        const op = for (l.commands) |c| {
            if (std.mem.eql(u8, c.name, name.string)) break c.op;
        } else {
            const msg = std.json.Stringify.valueAlloc(arena, .{ .type = "error", .code = "invalid_command", .@"error" = std.fmt.allocPrint(arena, "unknown command \"{s}\"", .{name.string}) catch "unknown command" }, .{}) catch return;
            return hub.reply(conn, msg);
        };
        _ = v.object.orderedRemove("op");
        const body = std.json.Stringify.valueAlloc(arena, v, .{}) catch return;
        app.runCommand(arena, conn, subject, op, body);
    }

    /// Run live-channel op `op` for connection `conn`: read-only (its writes are
    /// rolled back), with the connection at hand, traced like any call.
    fn runCommand(app: *const App, arena: std.mem.Allocator, conn: *live_mod.Hub.Conn, subject: []const u8, op: []const u8, body_in: []const u8) void {
        const hub = app.hub orelse return;
        const r = app.findAny(op) orelse return replyProblem(hub, conn, arena, Problem.framework(500, "internal", "live command op is not served"));
        var trace_buf: [trace_len]u8 = undefined;
        const trace = app.newTraceId(&trace_buf);
        const req: Request = .{ .method = .other, .path = "", .subject = if (subject.len > 0) subject else null };
        const body = switch (app.prepare(arena, r, req, body_in) catch return) {
            .refused => |p| return replyProblem(hub, conn, arena, p),
            .body => |b| b,
        };
        const started = std.Io.Clock.real.now(app.io).nanoseconds;
        var rec: Recording = .{};
        const res = app.runCommandLocked(arena, conn, r, body, trace, started, &rec) orelse return;
        app.record(arena, trace, r.name, "live", body, null, started, res, rec, null);
    }

    fn runCommandLocked(app: *const App, arena: std.mem.Allocator, conn: *live_mod.Hub.Conn, r: Route, body: []const u8, trace: []const u8, started: i96, rec: *Recording) ?Response {
        const hub = app.hub.?;
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        app.store.begin() catch return null;
        var tx: Tx = .{ .store = app.store, .arena = arena, .mode = .live, .op = r.name, .id_seed = trace, .io = app.io, .hub = hub, .live_conn = conn };
        const now: i64 = @intCast(started);
        tx.now_ns = now;
        const call: Call = .{ .arena = arena, .mode = .live, .body = body, .idempotency_key = null, .now_ns = now, .tx = &tx };
        const outcome = r.call(&call);
        app.store.rollback();
        rec.* = .{ .id_seed = tx.id_seed, .now_ns = now, .reads = tx.observed.items, .executed = true };
        return switch (outcome) {
            .err => |p| blk: {
                replyProblem(hub, conn, arena, p);
                break :blk problemResponse(arena, trace, p) catch return null;
            },
            .ok => |ok| blk: {
                app.deliver(tx.notices.items);
                break :blk .{ .status = 200, .body = okEnvelope(arena, trace, ok.data, null) catch return null };
            },
        };
    }

    fn replyProblem(hub: *live_mod.Hub, conn: *live_mod.Hub.Conn, arena: std.mem.Allocator, p: Problem) void {
        const msg = std.json.Stringify.valueAlloc(arena, .{ .type = "error", .code = p.code, .@"error" = p.detail orelse p.title }, .{}) catch return;
        hub.reply(conn, msg);
    }

    /// The client's address: the peer, or the last `X-Forwarded-For` hop when the peer
    /// is a trusted proxy.
    /// Whether the request came through a trusted proxy (`trusted_proxies`): only then
    /// may headers a proxy sets (`X-Forwarded-For`, a country header) be believed.
    pub fn fromProxy(app: *const App, req: Request) bool {
        const p = req.peer orelse req.caller orelse return false;
        for (app.trusted_proxies) |t| if (std.mem.eql(u8, t, p)) return true;
        return false;
    }

    pub fn clientIp(app: *const App, req: Request) ?[]const u8 {
        const peer = req.peer orelse req.caller;
        const p = peer orelse return null;
        for (app.trusted_proxies) |t| if (std.mem.eql(u8, t, p)) {
            const xff = headerOf(req, "x-forwarded-for") orelse return p;
            var it = std.mem.splitBackwardsScalar(u8, xff, ',');
            const last = std.mem.trim(u8, it.first(), " ");
            return if (last.len > 0) last else p;
        };
        return p;
    }

    /// Check `r.auth` and add the call context to `body` (`caller_member`,
    /// `request_member`). Returns the body to run, or the problem to answer.
    fn prepare(app: *const App, arena: std.mem.Allocator, r: Route, req: Request, body: []const u8) !union(enum) { body: []const u8, refused: Problem } {
        if (r.auth == .required and req.subject == null) return .{ .refused = unauthorized(req) };
        const wants_request = r.context.request or r.context.presence;
        if (r.auth == .none and !wants_request) return .{ .body = body };
        const trimmed = std.mem.trim(u8, body, " \t\r\n");
        if (trimmed.len < 2 or trimmed[0] != '{' or trimmed[trimmed.len - 1] != '}') return .{ .body = body };
        // Only a body that may name a reserved member is parsed here. Any other is an object
        // with the members below exactly when it is one without them, so the op's own decoding
        // finds what is wrong with it.
        if (mayReserve(trimmed)) {
            const v = std.json.parseFromSliceLeaky(std.json.Value, arena, trimmed, .{}) catch return .{ .body = body };
            for ([_][]const u8{ caller_member, request_member }) |m| if (v.object.get(m) != null) {
                var p = Problem.framework(400, "invalid_input", "Reserved input member");
                p.path = try std.fmt.allocPrint(arena, "/{s}", .{m});
                p.detail = try std.fmt.allocPrint(arena, "{s} is set by the server", .{m});
                return .{ .refused = p };
            };
        }
        var parts: std.ArrayList([]const u8) = .empty;
        if (r.auth != .none) try parts.append(arena, try std.fmt.allocPrint(arena, "\"{s}\":{s}", .{ caller_member, try std.json.Stringify.valueAlloc(arena, req.subject, .{}) }));
        const inner = std.mem.trim(u8, trimmed[1 .. trimmed.len - 1], " \t\r\n");
        if (inner.len > 0) try parts.append(arena, inner);
        if (wants_request) {
            var headers: std.json.ObjectMap = .empty;
            if (r.context.request) for (app.context_headers) |h| if (headerOf(req, h)) |val| try headers.put(arena, h, .{ .string = val });
            const ctx_json = try std.json.Stringify.valueAlloc(arena, .{
                .peer = if (r.context.request) req.peer orelse req.caller else null,
                .client_ip = if (r.context.request) app.clientIp(req) else null,
                .proxied = r.context.request and app.fromProxy(req),
                .headers = std.json.Value{ .object = headers },
                .online = if (r.context.presence) (if (app.hub) |h| h.online() else 0) else 0,
                .active_day = if (r.context.presence) try app.activeDay() else 0,
            }, .{});
            try parts.append(arena, try std.fmt.allocPrint(arena, "\"{s}\":{s}", .{ request_member, ctx_json }));
        }
        return .{ .body = try std.fmt.allocPrint(arena, "{{{s}}}", .{try std.mem.join(arena, ",", parts.items)}) };
    }

    /// Whether `body` can hold a reserved member's name, written out or with escapes. One
    /// character is looked for at a time, which is many times faster than a word.
    fn mayReserve(body: []const u8) bool {
        var at: usize = 0;
        while (std.mem.indexOfScalarPos(u8, body, at, '_')) |i| : (at = i + 1) {
            const rest_of = body[i..];
            if (std.mem.startsWith(u8, rest_of, caller_member) or std.mem.startsWith(u8, rest_of, request_member)) return true;
        }
        at = 0;
        while (std.mem.indexOfScalarPos(u8, body, at, '\\')) |i| : (at = i + 1) {
            if (i + 1 < body.len and body[i + 1] == 'u') return true;
        }
        return false;
    }

    fn activeDay(app: *const App) !usize {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        return app.store.activeSince(app.nowNs() - std.time.ns_per_day);
    }

    /// The Idempotency-Key as the host keeps it: per subject on routes with `auth`, so
    /// one caller's key never replays another's call.
    fn scopedKey(arena: std.mem.Allocator, r: Route, req: Request, key: ?[]const u8) !?[]const u8 {
        const k = key orelse return null;
        if (r.auth == .none) return k;
        const s = req.subject orelse return k;
        return try std.fmt.allocPrint(arena, "{s}/{s}", .{ s, k });
    }

    /// `runTraced` for a request: auth, context, per-subject key.
    pub fn runFor(app: *const App, arena: std.mem.Allocator, r: Route, mode: Mode, body: []const u8, key: ?[]const u8, trace: []const u8, req: Request, http: ?HttpCall) !Response {
        const input = switch (try app.prepare(arena, r, req, body)) {
            .refused => |p| return app.refuseAs(arena, trace, r.name, @tagName(mode), body, p, http, req.subject),
            .body => |b| b,
        };
        return app.runTraced(arena, r, mode, input, try scopedKey(arena, r, req, key), trace, req.caller, http);
    }

    fn route(app: *const App, arena: std.mem.Allocator, req: Request, trace: []const u8) !Response {
        if (req.body.len > app.max_body and (std.mem.eql(u8, req.path, "/mcp") or std.mem.startsWith(u8, req.path, "/op/")))
            return problemResponse(arena, trace, try rest.tooLarge(arena, app.max_body));
        if (std.mem.eql(u8, req.path, "/mcp")) return mcp.handle(app, arena, req, trace);
        if (req.method == .GET) {
            if (try app.document(arena, req, trace)) |res| return res;
        }
        const prefix = "/op/";
        if (!std.mem.startsWith(u8, req.path, prefix)) {
            if (try app.restRoute(arena, req, trace)) |res| return res;
            if (req.method == .GET) {
                if (app.site) |site| {
                    if (site.lookup(req.path, headerOf(req, "accept") orelse "")) |res| return res;
                }
            }
            var p = Problem.framework(404, "not_found", "No such endpoint");
            if (app.not_found == .rest) {
                p.detail = try std.fmt.allocPrint(arena, "no route {s} {s}", .{ @tagName(req.method), req.path });
                return rest.respond(arena, .{ .op = "", .binding = .{ .method = .GET, .path = "/" }, .path = req.path }, try problemResponse(arena, trace, p));
            }
            p.detail = "operations are at POST /op/{name}; see GET /llms.txt or /_agent/ops";
            return problemResponse(arena, trace, p);
        }
        var name = req.path[prefix.len..];
        const is_commit = std.mem.endsWith(u8, name, "/commit");
        if (is_commit) name = name[0 .. name.len - "/commit".len];

        if (req.method != .POST) {
            var p = Problem.framework(405, "method_not_allowed", "Operations are called with POST");
            p.detail = "POST /op/{name} with the input as a JSON body";
            return app.refuse(arena, trace, name, is_commit, req, p);
        }

        const r = app.find(name) orelse {
            var p = Problem.framework(404, "unknown_op", "Unknown operation");
            p.detail = try std.fmt.allocPrint(arena, "no operation named \"{s}\"", .{name});
            p.next = try app.closeNames(arena, name);
            return app.refuse(arena, trace, name, is_commit, req, p);
        };

        const key: ?[]const u8 = if (req.idempotency_key) |k| (if (k.len > 0) k else null) else null;
        if (r.idempotency_key_required and key == null) {
            var p = Problem.framework(428, "idempotency_key_required", "Idempotency-Key header required");
            p.detail = try std.fmt.allocPrint(arena, "\"{s}\" has side effects; send a unique Idempotency-Key header and reuse it on retries", .{r.name});
            return app.refuse(arena, trace, name, is_commit, req, p);
        }
        if (is_commit) {
            if (r.auth == .required and req.subject == null) return app.refuse(arena, trace, name, true, req, unauthorized(req));
            return shape(arena, req, try app.commitPlan(arena, req.body, try scopedKey(arena, r, req, key), trace, r, req));
        }

        const mode = parseMode(req.query) orelse {
            var p = Problem.framework(400, "invalid_input", "mode must be live or plan");
            p.path = "?mode";
            return app.refuse(arena, trace, name, is_commit, req, p);
        };
        return shape(arena, req, try app.runFor(arena, r, mode, req.body, key, trace, req, null));
    }

    /// A request on a REST binding (`Route.http`), or null when no binding has its path.
    /// The input comes from the path, query and body (`rest.assemble`); the call is
    /// `runAs` like at `/op`, and the stored envelope becomes a REST answer
    /// (`rest.respond`).
    fn restRoute(app: *const App, arena: std.mem.Allocator, req: Request, trace: []const u8) !?Response {
        const head = req.method == .HEAD;
        const found = switch (try rest.match(arena, app.routes, if (head) .GET else req.method, req.path)) {
            .none => return null,
            .wrong_method => |allow| {
                if (req.method == .OPTIONS) {
                    const hs = try arena.dupe(Header, &.{.{ .name = "Allow", .value = try std.mem.concat(arena, u8, &.{ allow, ", OPTIONS" }) }});
                    return .{ .status = 204, .body = "", .headers = hs };
                }
                return try rest.methodNotAllowed(arena, trace, allow);
            },
            .found => |f| f,
        };
        const r = found.route;
        const b = r.http.?;
        const in: rest.Incoming = .{ .op = r.name, .binding = b, .path = req.path, .query = req.query, .head = head };
        const call: HttpCall = .{ .method = if (head) "HEAD" else @tagName(req.method), .path = req.path };
        var limited = b;
        if (limited.max_body == null) limited.max_body = app.max_body;
        const input = switch (try rest.assemble(arena, limited, found.args, req.query, req.body)) {
            .ok => |text| text,
            .err => |p| return try rest.respond(arena, in, try app.refuseHttp(arena, trace, r.name, req.body, p, call, req.subject)),
        };
        var key: ?[]const u8 = if (req.idempotency_key) |k| (if (k.len > 0) k else null) else null;
        if (r.idempotency_key_required and key == null) {
            if (b.key == .optional) {
                // One call, under a key nobody else has: ids stay derived and unique.
                key = trace;
            } else {
                var p = Problem.framework(428, "idempotency_key_required", "Idempotency-Key header required");
                p.detail = try std.fmt.allocPrint(arena, "\"{s}\" has side effects; send a unique Idempotency-Key header and reuse it on retries", .{r.name});
                return try rest.respond(arena, in, try app.refuseHttp(arena, trace, r.name, input, p, call, req.subject));
            }
        }
        const mode = parseMode(req.query) orelse {
            var p = Problem.framework(400, "invalid_input", "mode must be live or plan");
            p.path = "?mode";
            return try rest.respond(arena, in, try app.refuseHttp(arena, trace, r.name, input, p, call, req.subject));
        };
        const res = try app.runFor(arena, r, mode, input, key, trace, req, call);
        return try rest.respond(arena, in, try shape(arena, req, res));
    }

    /// Answer an `/op` request refused before its operation ran (unknown op, wrong
    /// method, missing Idempotency-Key, bad mode), and trace it: every response's
    /// trace id resolves (contract section 9).
    fn refuse(app: *const App, arena: std.mem.Allocator, trace: []const u8, op: []const u8, is_commit: bool, req: Request, p: Problem) !Response {
        return app.refuseAs(arena, trace, op, if (is_commit) "commit" else "live", req.body, p, null, req.subject);
    }

    /// `refuse` for a REST call, traced with its method and path.
    fn refuseHttp(app: *const App, arena: std.mem.Allocator, trace: []const u8, op: []const u8, body: []const u8, p: Problem, call: HttpCall, subject: ?[]const u8) !Response {
        return app.refuseAs(arena, trace, op, "live", body, p, call, subject);
    }

    fn refuseAs(app: *const App, arena: std.mem.Allocator, trace: []const u8, op: []const u8, mode: []const u8, body: []const u8, p: Problem, http: ?HttpCall, subject: ?[]const u8) !Response {
        const started = std.Io.Clock.real.now(app.io).nanoseconds;
        const res = try problemResponse(arena, trace, p);
        app.record(arena, trace, op, mode, body, null, started, res, .{ .subject = subject }, http);
        return res;
    }

    /// Run one operation call end to end: idempotency replay, transaction, handler,
    /// plan or commit. Shared by `POST /op/{name}` and MCP `tools/call`. `key` must be
    /// non-null when the route requires one.
    /// The call is recorded as trace `trace` (see `GET /_agent/trace/{id}`).
    pub fn run(app: *const App, arena: std.mem.Allocator, r: Route, mode: Mode, body: []const u8, key: ?[]const u8, trace: []const u8) !Response {
        return app.runAs(arena, r, mode, body, key, trace, null);
    }

    /// `run`, charging the call's cost to `caller` (see `CostBudget`).
    pub fn runAs(app: *const App, arena: std.mem.Allocator, r: Route, mode: Mode, body: []const u8, key: ?[]const u8, trace: []const u8, caller: ?[]const u8) !Response {
        return app.runTraced(arena, r, mode, body, key, trace, caller, null);
    }

    /// `runAs`, tracing the REST method and path the call came in on (`http`).
    fn runTraced(app: *const App, arena: std.mem.Allocator, r: Route, mode: Mode, body: []const u8, key: ?[]const u8, trace: []const u8, caller: ?[]const u8, http: ?HttpCall) !Response {
        const started = std.Io.Clock.real.now(app.io).nanoseconds;
        var rec: Recording = .{ .may_defer = true };
        // The last commit this answer may tell of: its own, or the one a replay repeats.
        var ticket: u64 = 0;
        const res = res: {
            if (mode == .live and !r.idempotency_key_required and !r.job and r.gated_effects.len == 0 and (r.cost == 0 or app.cost_budget == null)) {
                // Nothing to look up or store: it never needs the lock.
                if (try app.readAside(arena, r, body, key, trace, &rec)) |res| break :res try app.charge(arena, r, caller, res);
            }
            app.lockForCall();
            defer app.unlockAfterCall();
            defer ticket = app.store.flusher.committed.load(.monotonic);
            rec.budget = app.awaitBudget(r, caller);
            break :res if (try app.overBudget(arena, r, caller, trace)) |refused|
                refused
            else
                try app.charge(arena, r, caller, try app.dispatch(arena, r, mode, body, key, trace, &rec));
        };
        app.record(arena, trace, r.name, @tagName(mode), body, key, started, res, rec, http);
        // An error here answers 500 `internal`, retryable: the same key learns the outcome.
        try app.store.flusher.wait(app.io, ticket);
        return res;
    }

    /// `run` without the lock and the trace: a job's replay, the approval gate, a job's
    /// start, or the call itself.
    fn dispatch(app: *const App, arena: std.mem.Allocator, r: Route, mode: Mode, body: []const u8, key: ?[]const u8, trace: []const u8, rec: *Recording) !Response {
        if (mode == .live and r.job) if (key) |k| if (try store_mod.jobFor(app.store, arena, r.name, k)) |j| {
            if (try jobReplay(arena, j, try inputHash(arena, body), trace)) |res| return res;
        };
        if (mode == .live and app.gates(r)) return app.gate(arena, r, body, key.?, trace, rec);
        if (mode == .live and r.job) return app.startJob(arena, r, body, key, trace);
        return app.execute(arena, r, mode, body, key, trace, null, null, null, rec);
    }

    /// A live call of a job op: check the input (the handler does not run), then queue
    /// the job and answer 202 `job_started`. Input errors are answered at once.
    fn startJob(app: *const App, arena: std.mem.Allocator, r: Route, body: []const u8, key: ?[]const u8, trace: []const u8) !Response {
        const now = app.nowNs();
        try app.store.begin();
        var tx: Tx = .{ .store = app.store, .arena = arena, .mode = .plan, .op = r.name, .id_seed = key orelse "job" };
        const call: Call = .{ .arena = arena, .mode = .plan, .body = body, .idempotency_key = key, .now_ns = now, .validate_only = true, .tx = &tx };
        const outcome = r.call(&call);
        app.store.rollback();
        switch (outcome) {
            .err => |p| return problemResponse(arena, trace, p),
            .ok => {},
        }
        return app.enqueueJob(arena, r.name, body, key orelse "", null, trace, now);
    }

    /// Store a queued job and answer 202 `job_started` with its URL.
    fn enqueueJob(app: *const App, arena: std.mem.Allocator, op: []const u8, input: []const u8, key: []const u8, token: ?[]const u8, trace: []const u8, now: i64) !Response {
        const id = try std.fmt.allocPrint(arena, "job_{s}", .{try app.randomHex(arena, 12)});
        try store_mod.saveJob(app.store, .{
            .id = id,
            .op = op,
            .idem_key = key,
            .input = input,
            .input_hash = try inputHash(arena, input),
            .commit_token = token,
            .status = "queued",
            .created_ns = now,
            .updated_ns = now,
            .trace = trace,
            .owner = try app.ownerOf(arena, op, input, null),
        });
        return jobResponse(arena, trace, id);
    }

    fn gates(app: *const App, r: Route) bool {
        if (r.gated_effects.len == 0) return false;
        if (!app.auto_approve) return true;
        for (app.auto_approve_except) |name| if (std.mem.eql(u8, name, r.name)) return true;
        return false;
    }

    /// A live call of a gated op: a retry gets the call's stored response once it ran,
    /// or its approval again; otherwise the handler runs as a plan (nothing applied)
    /// and a pending approval for the call is stored. Answers 202 `approval_required`.
    fn gate(app: *const App, arena: std.mem.Allocator, r: Route, body: []const u8, key: []const u8, trace: []const u8, rec: *Recording) !Response {
        const input_hash = try inputHash(arena, body);
        if (try app.store.recall(arena, r.name, key)) |m| {
            if (!std.mem.eql(u8, m.input_hash, input_hash)) return problemResponse(arena, trace, keyReused(r.name));
            return .{ .status = m.status, .body = try retrace(arena, m.response, trace), .replayed = true };
        }
        const now = app.nowNs();
        if (try store_mod.approvalFor(app.store, arena, r.name, key)) |a| {
            if (!std.mem.eql(u8, try inputHash(arena, a.input), input_hash)) return problemResponse(arena, trace, keyReused(r.name));
            if (!std.mem.eql(u8, approvalStatus(a, now), "expired")) return approvalResponse(arena, trace, a.id);
        }

        // The handler runs as a plan to validate the call and list its effects; a
        // gated call applies nothing until approved.
        try app.store.begin();
        var tx: Tx = .{ .store = app.store, .arena = arena, .mode = .plan, .op = r.name, .id_seed = key };
        const call: Call = .{ .arena = arena, .mode = .plan, .body = body, .idempotency_key = key, .now_ns = now, .tx = &tx };
        const outcome = r.call(&call);
        rec.reads = tx.observed.items;
        const effects = tx.effects();
        app.store.rollback();
        switch (outcome) {
            .err => |p| return problemResponse(arena, trace, p),
            .ok => {},
        }
        return app.requestApproval(arena, r, body, key, try effects, trace, now);
    }

    /// Store a pending approval for `body` and answer 202 with its URL.
    fn requestApproval(app: *const App, arena: std.mem.Allocator, r: Route, body: []const u8, key: []const u8, effects: []const Effect, trace: []const u8, now: i64) !Response {
        var all: std.ArrayList(Effect) = .empty;
        const what: []const u8 = if (effects.len > 0) effects[0].summary else r.name;
        for (r.gated_effects) |k| try all.append(arena, .{
            .kind = k,
            .target = if (effects.len > 0) effects[0].target else r.name,
            .summary = try std.fmt.allocPrint(arena, "{s} is {s}: {s}", .{ r.name, @tagName(k), what }),
        });
        try all.appendSlice(arena, effects);
        const id = try std.fmt.allocPrint(arena, "ap_{s}", .{try app.randomHex(arena, 12)});
        try store_mod.saveApproval(app.store, .{
            .id = id,
            .op = r.name,
            .idem_key = key,
            .input = body,
            .effects = try std.json.Stringify.valueAlloc(arena, all.items, .{}),
            .status = "pending",
            .requested_ns = now,
            .expires_ns = now + approval_ttl_ns,
            .trace = trace,
            .owner = try app.ownerOf(arena, r.name, body, null),
        });
        return approvalResponse(arena, trace, id);
    }

    /// The approval document served at `/_agent/approvals/{id}`, or null.
    pub fn approval(app: *const App, arena: std.mem.Allocator, id: []const u8) !?[]const u8 {
        return app.approvalAs(arena, id, null);
    }

    /// `approval` as `req` may see it; null reads as the operator.
    fn approvalAs(app: *const App, arena: std.mem.Allocator, id: []const u8, req: ?Request) !?[]const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        const a = (try store_mod.loadApproval(app.store, arena, id)) orelse return null;
        if (req) |q| if (!mayRead(q, a.owner)) return null;
        return try approvalJson(arena, a, app.nowNs());
    }

    /// Approval documents, newest first (only pending ones when `pending_only`).
    pub fn approvals(app: *const App, arena: std.mem.Allocator, pending_only: bool) ![]const []const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        const now = app.nowNs();
        const rows = try store_mod.listApprovals(app.store, arena, pending_only, 1000);
        var out: std.ArrayList([]const u8) = .empty;
        for (rows) |a| {
            if (pending_only and !std.mem.eql(u8, approvalStatus(a, now), "pending")) continue;
            try out.append(arena, try approvalJson(arena, a, now));
        }
        return out.items;
    }

    pub const DecideError = error{ ApprovalNotFound, ApprovalNotPending, UnknownOp };

    /// A human's decision on pending approval `id`. Approving runs the call (as a live
    /// call with the original Idempotency-Key, recorded under a new trace) and stores
    /// its envelope in the approval; rejecting runs nothing. When the call fails for a
    /// passing reason (`retryable`), the approval stays pending: approving it again sends
    /// outside services the same key, which a new request could not. `reason` is the human's
    /// free text, served as untrusted. Returns the approval document afterwards.
    /// Not reachable over HTTP: an agent must not approve its own request. From another
    /// process than the server, use `decideBeside`.
    pub fn decide(app: *const App, arena: std.mem.Allocator, id: []const u8, approve: bool, reason: ?[]const u8) ![]const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        var a = try app.pendingApproval(arena, id);
        if (approve and app.find(a.op) == null) return error.UnknownOp;
        a.decided_ns = app.nowNs();
        a.reason = reason;
        if (approve) {
            try app.runApproval(arena, &a);
        } else {
            a.status = "rejected";
            try store_mod.saveApproval(app.store, a);
        }
        return approvalJson(arena, a, app.nowNs());
    }

    /// `decide` for a shell command beside the server. A server that is running runs the
    /// call, because only it knows which records its other calls hold, and this waits for
    /// the end. Without one the call runs here.
    pub fn decideBeside(app: *const App, arena: std.mem.Allocator, id: []const u8, approve: bool, reason: ?[]const u8) ![]const u8 {
        var handed = false;
        var alone_since: ?i96 = null;
        while (true) {
            if (try ServerLock.take(app.io, arena, app.store)) |l| {
                defer l.release(app.io);
                if (handed) blk: {
                    // The server ended. After a restart the next one finishes the call, so
                    // give it time; else it is finished here.
                    const now = std.Io.Clock.awake.now(app.io).nanoseconds;
                    if (alone_since == null) alone_since = now;
                    if (now - alone_since.? < restart_grace_ns) break :blk;
                    app.store.mutex.lockUncancelable(app.io);
                    defer app.store.mutex.unlock(app.io);
                    var a = (try store_mod.loadApproval(app.store, arena, id)) orelse return error.ApprovalNotFound;
                    if (!isUnderWay(a)) return approvalJson(arena, a, app.nowNs());
                    a.decided_ns = app.nowNs();
                    try app.runApproval(arena, &a);
                    return approvalJson(arena, a, app.nowNs());
                } else {
                    _ = try app.settleCutApprovals(arena);
                    return app.decide(arena, id, approve, reason);
                }
            } else alone_since = null;
            if (!approve) return app.decide(arena, id, false, reason);
            if (!handed) {
                app.store.mutex.lockUncancelable(app.io);
                defer app.store.mutex.unlock(app.io);
                try app.store.begin();
                errdefer app.store.rollback();
                var a = try app.pendingApproval(arena, id);
                if (app.find(a.op) == null) return error.UnknownOp;
                a.status = "approving";
                a.decided_ns = app.nowNs();
                a.reason = reason;
                try store_mod.saveApproval(app.store, a);
                try app.store.commit();
                handed = true;
            } else {
                app.store.mutex.lockUncancelable(app.io);
                defer app.store.mutex.unlock(app.io);
                const a = (try store_mod.loadApproval(app.store, arena, id)) orelse return error.ApprovalNotFound;
                if (!isUnderWay(a)) return approvalJson(arena, a, app.nowNs());
            }
            try app.io.sleep(.fromNanoseconds(job_poll_ns), .awake);
        }
    }

    const restart_grace_ns = 10 * std.time.ns_per_s;

    /// Why the last run of a still pending approval failed (an envelope), for the human.
    pub fn approvalFailure(app: *const App, arena: std.mem.Allocator, id: []const u8) !?[]const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        const a = (try store_mod.loadApproval(app.store, arena, id)) orelse return null;
        return if (std.mem.eql(u8, a.status, "pending")) a.response else null;
    }

    /// Run the calls approved by `decideBeside`; how many ran. The server's task calls it.
    pub fn runApproved(app: *const App, gpa: std.mem.Allocator) !usize {
        var n: usize = 0;
        while (!app.store.stopping.load(.acquire)) : (n += 1) {
            var state: std.heap.ArenaAllocator = .init(gpa);
            defer state.deinit();
            const arena = state.allocator();
            app.store.mutex.lockUncancelable(app.io);
            defer app.store.mutex.unlock(app.io);
            var a = (try store_mod.nextApproving(app.store, arena)) orelse return n;
            try app.runApproval(arena, &a);
        }
        return n;
    }

    fn pendingApproval(app: *const App, arena: std.mem.Allocator, id: []const u8) !store_mod.Approval {
        const a = (try store_mod.loadApproval(app.store, arena, id)) orelse return error.ApprovalNotFound;
        if (isUnderWay(a) or !std.mem.eql(u8, approvalStatus(a, app.nowNs()), "pending")) return error.ApprovalNotPending;
        return a;
    }

    /// Run the call of `a`, which a human approved, and store what became of it.
    fn runApproval(app: *const App, arena: std.mem.Allocator, a: *store_mod.Approval) !void {
        var trace_buf: [trace_len]u8 = undefined;
        const trace = app.newTraceId(&trace_buf);
        const started = std.Io.Clock.real.now(app.io).nanoseconds;
        var rec: Recording = .{};
        a.status = "running"; // see settleCutApprovals
        try store_mod.saveApproval(app.store, a.*);
        const res: Response = if (app.find(a.op)) |r| blk: {
            // A job op's approval starts its job (contract 2.1); the approval's response
            // is then the 202 job_started envelope.
            const out = if (r.job)
                app.startApprovedJob(arena, a, trace)
            else
                app.execute(arena, r, .live, a.input, a.idem_key, trace, null, null, null, &rec);
            break :blk out catch |err| {
                var p = Problem.framework(500, "internal", "Internal error");
                p.detail = @errorName(err);
                p.retryable = true;
                break :blk try problemResponse(arena, trace, p);
            };
        } else try problemResponse(arena, trace, Problem.framework(500, "internal", "The operation is no longer served"));
        if (rec.interrupted) {
            // The next server runs it: the human's yes stands.
            a.status = "approving";
        } else {
            app.recordBetween(arena, trace, a.op, "live", a.input, a.idem_key, started, res, rec);
            a.response = res.body;
            a.status = "approved";
            if (res.status >= 500 and try isRetryable(arena, res.body)) {
                a.status = "pending";
                a.decided_ns = 0;
                a.reason = null;
            }
        }
        try store_mod.saveApproval(app.store, a.*);
    }

    /// Queue an approved call's job. In one transaction with the approval's end, or a
    /// crash in between would leave a job running whose call a human could still reject.
    fn startApprovedJob(app: *const App, arena: std.mem.Allocator, a: *store_mod.Approval, trace: []const u8) !Response {
        try app.store.begin();
        errdefer app.store.rollback();
        const res = try app.enqueueJob(arena, a.op, a.input, a.idem_key, null, trace, app.nowNs());
        var ended = a.*;
        ended.status = "approved";
        ended.response = res.body;
        try store_mod.saveApproval(app.store, ended);
        try app.store.commit();
        return res;
    }

    /// Approved calls cut off by the end of a process: those whose writes were applied are
    /// `approved` with their answer; the rest go back to a human, and this returns how
    /// many. Only for the process that holds the `ServerLock`.
    fn settleCutApprovals(app: *const App, gpa: std.mem.Allocator) !usize {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        var state: std.heap.ArenaAllocator = .init(gpa);
        defer state.deinit();
        const arena = state.allocator();
        var back: usize = 0;
        while (try store_mod.nextCutApproval(app.store, arena)) |cut| {
            var a = cut;
            if (try app.store.recall(arena, a.op, a.idem_key)) |m| {
                a.status = "approved";
                a.response = m.response;
            } else {
                a.status = "pending";
                a.decided_ns = 0;
                a.reason = null;
                a.response = "{\"ok\":false,\"error\":{\"code\":\"internal\",\"title\":\"The process died during the call\",\"retryable\":true}}";
                back += 1;
            }
            try store_mod.saveApproval(app.store, a);
        }
        return back;
    }

    fn isRetryable(arena: std.mem.Allocator, envelope: []const u8) !bool {
        const E = struct { @"error": struct { retryable: bool = false } };
        const e = std.json.parseFromSliceLeaky(E, arena, envelope, .{ .ignore_unknown_fields = true }) catch return false;
        return e.@"error".retryable;
    }

    /// Approved, and its call not ended yet.
    fn isUnderWay(a: store_mod.Approval) bool {
        return std.mem.eql(u8, a.status, "approving") or std.mem.eql(u8, a.status, "running");
    }

    /// Run queued jobs one after another until none is left, and return how many ran.
    /// The transport's worker calls this every `job_poll_ns`; tests call it to run jobs
    /// at a point they choose. A run is a live call (or, for a job a commit started, the
    /// plan's commit) with the job's Idempotency-Key, recorded under a new trace; its
    /// envelope becomes the job's `response`. A job left `running` by a stopped process
    /// runs again. `gpa` backs one arena per job.
    pub fn runJobs(app: *const App, gpa: std.mem.Allocator) !usize {
        var n: usize = 0;
        while (true) {
            // A queue must not hold up a shutdown: what is left runs after the restart.
            app.io.checkCancel() catch app.store.stopping.store(true, .release);
            if (app.store.stopping.load(.acquire)) return n;
            var state: std.heap.ArenaAllocator = .init(gpa);
            defer state.deinit();
            if (!try app.runNextJob(state.allocator())) return n;
            n += 1;
        }
    }

    fn runNextJob(app: *const App, arena: std.mem.Allocator) !bool {
        var trace_buf: [trace_len]u8 = undefined;
        const trace = app.newTraceId(&trace_buf);
        const id = (try app.claimJob(arena, trace)) orelse return false;
        // The lock was released in between, so a GET or an event stream sees `running`.
        app.lockForCall();
        defer app.unlockAfterCall();
        var j = (try store_mod.loadJob(app.store, arena, id)) orelse return true;
        if (!std.mem.eql(u8, j.status, "running")) return true;
        // Listed while it runs, so GETs and event streams see it (and its progress)
        // without waiting for the store lock this run holds.
        app.store.running.start(app.io, j);
        defer app.store.running.finish(app.io, id);
        const key: ?[]const u8 = if (j.idem_key.len > 0) j.idem_key else null;
        const body = if (j.commit_token) |token| try std.json.Stringify.valueAlloc(arena, .{ .commit_token = token }, .{}) else j.input;
        const started = std.Io.Clock.real.now(app.io).nanoseconds;
        var rec: Recording = .{ .job_id = id };
        const res: Response = if (j.starts > max_job_starts and !try app.jobIsDone(arena, j)) blk: {
            log.warn("job {s} ({s}) is given up: the server stopped during each of its {d} runs", .{ j.id, j.op, max_job_starts });
            var p = Problem.framework(500, "job_abandoned", "The server stopped every time it ran this job");
            p.detail = try std.fmt.allocPrint(arena, "it was started {d} times; its writes were not applied, but an outside service it calls may have acted", .{max_job_starts});
            break :blk try problemResponse(arena, trace, p);
        } else if (app.find(j.op)) |r| blk: {
            const out = if (j.commit_token != null)
                app.commitLocked(arena, body, key, trace, r, &rec, true)
            else
                app.execute(arena, r, .live, body, key, trace, null, null, null, &rec);
            break :blk out catch |err| {
                var p = Problem.framework(500, "internal", "Internal error");
                p.detail = @errorName(err);
                p.retryable = true;
                break :blk try problemResponse(arena, trace, p);
            };
        } else try problemResponse(arena, trace, Problem.framework(500, "internal", "The job's operation is no longer served"));
        if (std.mem.indexOf(u8, res.body, "\"code\":\"records_in_doubt\"") != null and res.status == 503) {
            // Later: behind the jobs that wait, and not at once again.
            j.status = "queued";
            j.starts -= 1;
            j.updated_ns = app.nowNs();
            try store_mod.saveJob(app.store, j);
            return false;
        }
        if (rec.interrupted) {
            // Still `running`: the next server runs it again, with the same key outside.
            j.starts -= 1;
            try store_mod.saveJob(app.store, j);
            return true;
        }
        app.recordBetween(arena, trace, j.op, if (j.commit_token != null) "commit" else "live", body, key, started, res, rec);
        j.status = if (res.status == 200) "succeeded" else "failed";
        j.response = res.body;
        j.response_status = res.status;
        j.updated_ns = app.nowNs();
        try store_mod.saveJob(app.store, j);
        return true;
    }

    fn hasSchedules(app: *const App) bool {
        for (app.routes) |r| if (r.every_ns != null) return true;
        return false;
    }

    /// Call every scheduled op (`Route.every_ns`) whose current interval has not had its
    /// call yet, one after another, and return how many calls changed something. `serve`
    /// does this every `job_poll_ns`; `state` has one entry per route and is the caller's
    /// to keep between calls. `gpa` backs one arena per call.
    ///
    /// - The Idempotency-Key is `schedule:{op}:{start of the interval in ms}`, so an
    ///   interval's changes are made once, also when the server dies in between.
    /// - Intervals that passed while the server was down or busy are skipped: the op gets
    ///   one call and does what is due by `Call.now_ns`.
    /// - A call that changes nothing leaves nothing: no key, no trace, no wait for the
    ///   disk. An op that looks for work every second costs one read when there is none.
    /// - One that fails with a retryable problem is called again for the same interval,
    ///   after 1 s and up to 60 s, until the next begins. Any other problem ends it.
    pub fn runSchedules(app: *const App, gpa: std.mem.Allocator, state: []Scheduled) !usize {
        std.debug.assert(state.len == app.routes.len);
        var n: usize = 0;
        for (app.routes, state) |r, *s| {
            const every = r.every_ns orelse continue;
            if (app.store.stopping.load(.acquire)) return n;
            const now = app.nowNs();
            const start = @divFloor(now, every) * every;
            // Equal, or the clock was set back: wait until it is past what was done.
            if (start <= s.done) continue;
            if (s.failing == start and now < s.retry_at) continue;
            var arena_state: std.heap.ArenaAllocator = .init(gpa);
            defer arena_state.deinit();
            switch (try app.runScheduled(arena_state.allocator(), r, start)) {
                .idle => s.done = start,
                .changed => {
                    s.done = start;
                    n += 1;
                },
                .again => {
                    s.wait_ns = if (s.failing == start) @min(s.wait_ns * 2, Scheduled.last_retry_ns) else Scheduled.first_retry_ns;
                    s.failing = start;
                    s.retry_at = app.nowNs() +| s.wait_ns;
                },
            }
        }
        return n;
    }

    fn runScheduled(app: *const App, arena: std.mem.Allocator, r: Route, start: i64) !enum { idle, changed, again } {
        var trace_buf: [trace_len]u8 = undefined;
        const trace = app.newTraceId(&trace_buf);
        const key = try std.fmt.allocPrint(arena, "schedule:{s}:{d}", .{ r.name, @divFloor(start, std.time.ns_per_ms) });
        const started = std.Io.Clock.real.now(app.io).nanoseconds;
        var rec: Recording = .{ .quiet = true };
        const res = res: {
            app.lockForCall();
            defer app.unlockAfterCall();
            break :res app.execute(arena, r, .live, "{}", key, trace, null, null, null, &rec) catch |err| {
                var p = Problem.framework(500, "internal", "Internal error");
                p.detail = @errorName(err);
                p.retryable = true;
                break :res try problemResponse(arena, trace, p);
            };
        };
        if (rec.interrupted) return .again; // the next server goes on with it
        if (res.status == 200 and (rec.idle or res.replayed)) return .idle;
        app.record(arena, trace, r.name, "live", "{}", key, started, res, rec, null);
        if (res.status == 200) return .changed;
        const again = res.status >= 500 or try isRetryable(arena, res.body);
        log.warn("scheduled {s} failed{s}: {s}", .{ r.name, if (again) ", to be tried again" else "", res.body });
        return if (again) .again else .idle;
    }

    /// How often a job is started when the process dies during each run. Then it fails with
    /// `job_abandoned`, or a job that kills the server would do so forever, and keep the
    /// jobs behind it from running. Below systemd's default of five starts.
    pub const max_job_starts = 3;

    /// Whether an earlier run applied the job's writes and only the answer is missing.
    fn jobIsDone(app: *const App, arena: std.mem.Allocator, j: store_mod.Job) !bool {
        if (j.idem_key.len > 0) if (try app.store.recall(arena, j.op, j.idem_key) != null) return true;
        const plan = (try app.store.loadPlan(arena, j.commit_token orelse return false)) orelse return false;
        return plan.used and plan.externals.len == 0;
    }

    /// Mark the next job to run as `running` under `trace`; its id, or null.
    fn claimJob(app: *const App, arena: std.mem.Allocator, trace: []const u8) !?[]const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        var j = (try store_mod.nextJob(app.store, arena)) orelse return null;
        j.status = "running";
        j.starts +|= 1;
        j.trace = try arena.dupe(u8, trace);
        j.updated_ns = app.nowNs();
        try store_mod.saveJob(app.store, j);
        return j.id;
    }

    /// The job document served at `/_agent/jobs/{id}`, or null.
    pub fn job(app: *const App, arena: std.mem.Allocator, id: []const u8) !?[]const u8 {
        return app.jobAs(arena, id, null);
    }

    /// `job` as `req` may see it; null reads as the operator.
    fn jobAs(app: *const App, arena: std.mem.Allocator, id: []const u8, req: ?Request) !?[]const u8 {
        if (try app.store.running.snapshot(app.io, arena, id)) |rj| {
            if (req) |q| if (!mayRead(q, rj.owner)) return null;
            return try runningJson(arena, rj);
        }
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        const j = (try store_mod.loadJob(app.store, arena, id)) orelse return null;
        if (req) |q| if (!mayRead(q, j.owner)) return null;
        return try jobJson(arena, j);
    }

    /// Job documents, newest first (only queued and running ones when `active_only`).
    pub fn jobs(app: *const App, arena: std.mem.Allocator, active_only: bool) ![]const []const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        var out: std.ArrayList([]const u8) = .empty;
        for (try store_mod.listJobs(app.store, arena, active_only, 1000)) |j| try out.append(arena, try jobJson(arena, j));
        return out.items;
    }

    /// Create the indexes tables declared (`Store.buildIndexes`), one table per lock, so
    /// requests run in between. The transport's worker calls it (`runWorker`).
    pub fn buildIndexes(app: *const App, gpa: std.mem.Allocator) !void {
        while (true) {
            var state: std.heap.ArenaAllocator = .init(gpa);
            defer state.deinit();
            app.store.mutex.lockUncancelable(app.io);
            defer app.store.mutex.unlock(app.io);
            if (!try app.store.buildIndexes(state.allocator())) return;
        }
    }

    /// Forget a batch of the calls that ended before `retry_window_ns`, and expired plans
    /// and budget windows (`Store.prune`). Returns whether there may be more. The
    /// transport's worker calls it (`runWorker`).
    pub fn prune(app: *const App) !bool {
        if (app.retry_window_ns <= 0) return false;
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        const now = app.nowNs();
        const budget_window = @max(if (app.cost_budget) |b| b.window_ns else 0, std.time.ns_per_day);
        app.store.sync(false);
        defer app.store.sync(true);
        try app.store.begin();
        errdefer app.store.rollback();
        const more = try app.store.prune(now, app.retry_window_ns, now - budget_window);
        try app.store.commit();
        return more;
    }

    pub const CancelError = error{ JobNotFound, JobNotQueued };

    /// Cancel queued job `id`: it never runs, and a retry with its Idempotency-Key starts
    /// a new job. A running or finished job cannot be cancelled. Returns the job document.
    /// The contract defines no cancel request, so this is not reachable over HTTP; it is
    /// `<app> jobs cancel ID`.
    pub fn cancelJob(app: *const App, arena: std.mem.Allocator, id: []const u8) ![]const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        var j = (try store_mod.loadJob(app.store, arena, id)) orelse return error.JobNotFound;
        if (!std.mem.eql(u8, j.status, "queued")) return error.JobNotQueued;
        j.status = "cancelled";
        j.updated_ns = app.nowNs();
        try store_mod.saveJob(app.store, j);
        return jobJson(arena, j);
    }

    /// Send job `id` as server-sent events until it ends (contract 2.1): one event per
    /// change (of status, or of a running job's progress), named after the status, whose
    /// `data` is the job document, then return. Returns at once for an unknown job.
    /// `sink.send(bytes)` writes one event; `gpa` backs the scratch memory of each look.
    pub fn streamJob(app: *const App, gpa: std.mem.Allocator, id: []const u8, sink: anytype) !void {
        var last: std.ArrayList(u8) = .empty;
        defer last.deinit(gpa);
        while (true) {
            var state: std.heap.ArenaAllocator = .init(gpa);
            defer state.deinit();
            const arena = state.allocator();
            const status: []const u8, const doc: []const u8 = if (try app.store.running.snapshot(app.io, arena, id)) |rj|
                .{ "running", try runningJson(arena, rj) }
            else blk: {
                app.store.mutex.lockUncancelable(app.io);
                defer app.store.mutex.unlock(app.io);
                const j = (try store_mod.loadJob(app.store, arena, id)) orelse return;
                break :blk .{ j.status, try jobJson(arena, j) };
            };
            // `updated_at` moves with each progress report, so the document says when
            // something changed.
            if (!std.mem.eql(u8, doc, last.items)) {
                try sink.send(try std.fmt.allocPrint(arena, "event: {s}\ndata: {s}\n\n", .{ status, doc }));
                last.clearRetainingCapacity();
                try last.appendSlice(gpa, doc);
            }
            if (jobEnded(status) or app.store.stopping.load(.acquire)) return;
            try app.io.sleep(.fromNanoseconds(job_poll_ns), .awake);
        }
    }

    /// The caller's budget window as of now: a new one when none exists or it ended.
    fn usageNow(app: *const App, caller: []const u8, b: CostBudget, now: i64) !Store.Usage {
        if (try app.store.usage(caller)) |u| if (now < u.window_start_ns + b.window_ns) return u;
        return .{ .window_start_ns = now, .used = 0 };
    }

    /// 429 `budget_exceeded` when `caller` cannot afford one call of `r`; null otherwise.
    fn overBudget(app: *const App, arena: std.mem.Allocator, r: Route, caller: ?[]const u8, trace: []const u8) !?Response {
        const b = app.cost_budget orelse return null;
        if (r.cost == 0) return null;
        const now = app.nowNs();
        const u = try app.usageNow(caller orelse "-", b, now);
        const left: i64 = @as(i64, b.units) - u.used;
        if (left >= r.cost) return null;
        var p = Problem.framework(429, "budget_exceeded", "Cost budget exhausted");
        const wait_ns = u.window_start_ns + b.window_ns - now;
        p.retry_after = @intCast(@max(1, @divFloor(wait_ns + std.time.ns_per_s - 1, std.time.ns_per_s)));
        p.retryable = true;
        p.detail = try std.fmt.allocPrint(arena, "\"{s}\" costs {d} units and {d} of {d} are left in this window; retry after retry_after seconds", .{ r.name, r.cost, @max(0, left), b.units });
        const res = try problemResponse(arena, trace, p);
        return .{ .status = 429, .body = try withCost(arena, res.body, 0, @intCast(@max(0, left))) };
    }

    /// Spend `r.cost` from `caller`'s budget for answer `res` (a replay is free) and put
    /// `cost: {units, remaining}` in its envelope. Ops without a cost are left alone.
    fn charge(app: *const App, arena: std.mem.Allocator, r: Route, caller: ?[]const u8, res: Response) !Response {
        if (r.cost == 0 or res.body.len == 0) return res;
        const units: u32 = if (res.replayed) 0 else r.cost;
        var remaining: ?u32 = null;
        if (app.cost_budget) |b| {
            const who = caller orelse "-";
            var u = try app.usageNow(who, b, app.nowNs());
            u.used += units;
            try app.store.saveUsage(who, u);
            remaining = @intCast(@max(0, @as(i64, b.units) - u.used));
        }
        var out = res;
        out.body = try withCost(arena, res.body, units, remaining);
        return out;
    }

    fn nowNs(app: *const App) i64 {
        return @intCast(std.Io.Clock.real.now(app.io).nanoseconds);
    }

    /// The REST route a call came in on, for its trace (`http: {method, path}`).
    pub const HttpCall = struct { method: []const u8, path: []const u8 };

    /// What a call leaves behind for its trace.
    const Recording = struct {
        id_seed: ?[]const u8 = null,
        now_ns: ?i64 = null,
        reads: []const store_mod.Observed = &.{},
        effects: []const Effect = &.{},
        /// The handler ran (so the call can be replayed).
        executed: bool = false,
        /// A commit's planned request body, traced as its input in place of the token.
        input: ?[]const u8 = null,
        /// The versions a commit checked: its plan's reads.
        plan_reads: []const store_mod.Read = &.{},
        /// Outside calls the handler made, with their responses (replay hands them back).
        externals: []const store_mod.ExternalCall = &.{},
        /// Set by the caller before a job's run: the job the handler's `Tx.progress`
        /// reports to. An input, kept when the rest is filled in.
        /// The server stopped during an outside call; nothing was applied.
        interrupted: bool = false,
        job_id: ?[]const u8 = null,
        /// Set by the caller: it waits for the disk itself, after it let go of the store
        /// lock, so the call's commit need not (flush.zig).
        may_defer: bool = false,
        /// Set by the caller: a call that changes nothing leaves nothing (`runSchedules`),
        /// and is then `idle`.
        quiet: bool = false,
        idle: bool = false,
        /// Set by the caller: whose budget the call spends (`awaitBudget`).
        budget: ?[]const u8 = null,
        /// The subject of a call refused before its body said who made it (`ownerOf`).
        subject: ?[]const u8 = null,
        /// Credentials the call issued: the trace holds "<credential>" in their place.
        issued: []const []const u8 = &.{},
    };

    fn interrupted(arena: std.mem.Allocator, trace: []const u8, rec: *Recording) !Response {
        rec.interrupted = true;
        var p = Problem.framework(503, "shutting_down", "The server is shutting down");
        p.detail = "an outside call was cut short and nothing was applied; send the call again with the same Idempotency-Key";
        p.retryable = true;
        return problemResponse(arena, trace, p);
    }

    /// `run` with the lock held already and without the trace. `id_seed` overrides the seed for new
    /// ids (trace replay); otherwise it is the key, or random.
    /// `now_ns` likewise overrides the call's clock, and `recorded_externals` the
    /// responses of outside calls (trace replay).
    ///
    /// A live call releases the store lock while an outside service answers: the handler
    /// is stopped at the call, its transaction rolled back, and it runs again from the
    /// start once the answer is there. Meanwhile the call holds claims (claims.zig) on
    /// what it read and wrote, its key and its caller's budget.
    fn execute(app: *const App, arena: std.mem.Allocator, r: Route, mode: Mode, body: []const u8, key: ?[]const u8, trace: []const u8, id_seed: ?[]const u8, now_ns: ?i64, recorded_externals: ?[]const store_mod.ExternalCall, rec: *Recording) !Response {
        const claims = &app.store.claims;
        const input_hash = try inputHash(arena, body);
        var holder: claims_mod.Holder = .{};
        defer claims.release(app.io, &holder);
        // In a shell beside the server: what calls on the server hold right now.
        defer if (app.hold_lock) app.store.dropOrphans(app.io);
        const for_real = mode == .live and recorded_externals == null;
        const key_item: ?claims_mod.Item = if (key) |k| try claims_mod.keyItem(arena, r.name, k) else null;
        // The same call, sent again while the first is outside, waits for its answer.
        if (for_real) if (key_item) |item| {
            try claims.adopt(app.io, arena, &holder, item);
            app.waitForClaim(&holder, item) catch |err| return app.refusedClaim(arena, trace, err, &holder, item);
        };
        defer if (holder.stored and !rec.interrupted) app.store.dropHeld(r.name, key.?) catch |err| log.warn("a finished call still holds its records: {s}", .{@errorName(err)});
        if (r.idempotency_key_required and id_seed == null) {
            if (try app.store.recall(arena, r.name, key.?)) |m| {
                if (!std.mem.eql(u8, m.input_hash, input_hash)) return problemResponse(arena, trace, keyReused(r.name));
                // The stored response, under this request's own trace id.
                return .{ .status = m.status, .body = try retrace(arena, m.response, trace), .replayed = true };
            }
        }

        const seed = id_seed orelse key orelse try app.randomHex(arena, 16);
        const now: i64 = now_ns orelse @intCast(std.Io.Clock.real.now(app.io).nanoseconds);
        const inputs = .{ .job_id = rec.job_id, .budget = rec.budget, .quiet = rec.quiet };
        const may_defer = for_real and rec.may_defer and !app.hold_lock;
        var deferred = false;
        defer if (deferred) app.store.sync(true);
        var known: []const store_mod.Attempt = &.{};
        var rounds: usize = 0;
        var done = false;
        var tx: Tx = undefined;
        // A job that only reads, or a read with a cost, needs the lock before and after.
        var read: ?Aside = null;
        if (for_real and r.reads_only and app.store.readers.all.len > 0) aside: {
            const budget: ?claims_mod.Item = if (inputs.budget) |who| budgetItem(who) else null;
            if (budget) |b| if (claims.conflict(&holder, b) != null) break :aside;
            if (budget) |b| try claims.add(arena, &holder, b);
            if (key_item) |k| try claims.add(arena, &holder, k);
            const measured = app.stopHold();
            app.store.mutex.unlock(app.io);
            read = app.aside(arena, r, body, key, seed, now, inputs.job_id);
            app.store.mutex.lockUncancelable(app.io);
            app.goOn(measured);
        }
        const outcome = if (read) |a| outcome: {
            tx = a.tx;
            deferred = may_defer and app.store.deferSync();
            try app.store.begin();
            break :outcome a.outcome;
        } else while (true) : (rounds += 1) {
            deferred = may_defer and app.store.deferSync();
            try app.store.begin();
            if (for_real and app.hold_lock) {
                app.store.dropOrphans(app.io);
                _ = try app.store.loadHeld(arena, std.math.maxInt(i64));
                if (key_item) |k| try claims.adopt(app.io, arena, &holder, k);
            }
            tx = .{
                .store = app.store,
                .arena = arena,
                .mode = mode,
                .op = r.name,
                .id_seed = seed,
                .now_ns = now,
                .externals = app.externals,
                .io = app.io,
                .recorded_externals = recorded_externals,
                .job_id = inputs.job_id,
                .leaves = for_real and !app.hold_lock and rounds < max_rounds,
                .holder = &holder,
                .known = known,
            };
            const call: Call = .{ .arena = arena, .mode = mode, .body = body, .idempotency_key = key, .now_ns = now, .tx = &tx };
            const outcome = r.call(&call);
            const halt = tx.halted orelse break outcome;
            app.store.rollback();
            // What it stores before it goes outside must be on the disk by then, and
            // others get the lock meanwhile.
            if (deferred) app.store.sync(true);
            deferred = false;
            switch (halt) {
                .main => unreachable, // it has the store
                .blocked => |item| app.waitForClaim(&holder, item) catch |err| return app.refusedClaim(arena, trace, err, &holder, item),
                .outside => |out| {
                    if (try app.claimAll(arena, &holder, &tx, key_item, inputs.budget)) |taken| {
                        app.waitForClaim(&holder, taken) catch |err| return app.refusedClaim(arena, trace, err, &holder, taken);
                        // What it read may have changed: decide again before going outside.
                        known = tx.attempts.items;
                        continue;
                    }
                    // Should the server die now, the next one knows.
                    if (key) |k| {
                        try app.store.saveHeld(arena, r.name, k, try toStore(arena, &holder), now);
                        holder.stored = true;
                    }
                    const response: ?[]const u8 = blk: {
                        const measured = app.stopHold();
                        app.store.mutex.unlock(app.io);
                        defer {
                            app.store.mutex.lockUncancelable(app.io);
                            app.goOn(measured);
                        }
                        const ext = app.externals.?;
                        const from = std.Io.Clock.awake.now(app.io).nanoseconds;
                        const got = ext.call(ext.ctx, out.request) catch |err| failed: {
                            tx.interrupted = app.store.interrupted(err);
                            break :failed null;
                        };
                        if (app.metrics) |m| m.outside(app.io, out.request.service, got != null, std.Io.Clock.awake.now(app.io).nanoseconds - from);
                        break :blk got;
                    };
                    // Not the service's failure, so the handler does not get to decide on it.
                    if (tx.interrupted) return interrupted(arena, trace, rec);
                    try tx.attempts.append(arena, .{ .service = out.request.service, .request = out.request.request, .money = out.money, .response = response });
                },
            }
            known = tx.attempts.items;
        };
        defer if (!done) app.store.rollback();
        if (tx.interrupted) return interrupted(arena, trace, rec);
        rec.* = .{ .id_seed = tx.id_seed, .now_ns = now, .reads = tx.observed.items, .executed = true, .externals = tx.calls.items, .job_id = inputs.job_id, .budget = inputs.budget, .issued = tx.issued.items, .quiet = inputs.quiet };
        const data, const next_cursor = switch (outcome) {
            .err => |p| return problemResponse(arena, trace, p),
            .ok => |ok| .{ ok.data, ok.next_cursor },
        };
        // A trace lists applied effects only; a plan applies none (contract section 9).
        if (mode == .live) rec.effects = try tx.effects();
        if (rec.quiet and tx.writes.items.len == 0 and tx.attempts.items.len == 0 and tx.calls.items.len == 0 and tx.issued.items.len == 0 and tx.notices.items.len == 0) {
            rec.idle = true;
            return .{ .status = 200, .body = "" };
        }

        switch (mode) {
            .live => {
                const envelope = try okEnvelopeCursor(arena, trace, data, null, next_cursor);
                if (r.idempotency_key_required)
                    try app.store.remember(r.name, key.?, now, .{ .input_hash = input_hash, .status = 200, .response = envelope });
                if (holder.stored) try app.store.dropHeld(r.name, key.?);
                if (deferred) try app.store.commitUnsynced() else try app.store.commit();
                holder.stored = false;
                done = true;
                app.deliver(tx.notices.items);
                return .{ .status = 200, .body = envelope };
            },
            .plan => {
                const token = try std.fmt.allocPrint(arena, "ct_{s}", .{try app.randomHex(arena, 16)});
                const expires_ns: i64 = @intCast(@divFloor(std.Io.Clock.real.now(app.io).nanoseconds, 1) + plan_ttl_ns);
                try app.store.savePlan(arena, token, .{
                    .op = r.name,
                    .idem_key = key orelse "",
                    .input_hash = input_hash,
                    .reads = tx.reads.items,
                    .writes = tx.writes.items,
                    .data = data,
                    .expires_ns = expires_ns,
                    .used = false,
                    .input = body,
                    .externals = tx.calls.items,
                });
                try app.store.commit();
                done = true;
                const plan_json = try std.json.Stringify.valueAlloc(arena, .{
                    .effects = try tx.effects(),
                    .commit_token = token,
                    .expires_at = try rfc3339(arena, expires_ns),
                }, .{});
                return .{ .status = 200, .body = try okEnvelopeCursor(arena, trace, data, plan_json, next_cursor) };
            },
        }
    }

    /// Runs of one handler that may leave the store lock; after that it is held.
    const max_rounds = 64;

    /// Claim for `h` everything `tx` read and wrote, its key and budget; or claim nothing
    /// and return an item another call holds.
    fn claimAll(app: *const App, arena: std.mem.Allocator, h: *claims_mod.Holder, tx: *const Tx, key_item: ?claims_mod.Item, budget: ?[]const u8) !?claims_mod.Item {
        var items: std.ArrayList(claims_mod.Item) = .empty;
        if (key_item) |i| try items.append(arena, i);
        if (budget) |who| try items.append(arena, budgetItem(who));
        for (tx.observed.items) |o| {
            // Written by the host at every request with a credential, not by calls.
            if (std.mem.eql(u8, o.table, Store.seen_table)) continue;
            try items.append(arena, .{ .table = o.table, .id = if (o.kind == .get) o.id else null });
        }
        for (tx.writes.items) |w| try items.append(arena, .{ .table = w.table, .id = w.id });
        for (items.items) |i| if (app.store.claims.conflict(h, i) != null) return i;
        for (items.items) |i| try app.store.claims.add(arena, h, i);
        return null;
    }

    fn budgetItem(caller: []const u8) claims_mod.Item {
        return .{ .table = "\x00budget", .id = caller };
    }

    /// Wait for a call of `caller` that is outside and not charged yet, so its budget is
    /// not spent twice; whose budget a call of `r` spends, or null.
    fn awaitBudget(app: *const App, r: Route, caller: ?[]const u8) ?[]const u8 {
        if (r.cost == 0 or app.cost_budget == null) return null;
        const who = caller orelse "-";
        var h: claims_mod.Holder = .{};
        app.waitForClaim(&h, budgetItem(who)) catch unreachable; // holds nothing
        return who;
    }

    /// What another server must know of `h`'s claims: the records. The key is stored beside
    /// them, and a budget is not worth refusing calls for.
    fn toStore(arena: std.mem.Allocator, h: *const claims_mod.Holder) ![]const claims_mod.Item {
        var out: std.ArrayList(claims_mod.Item) = .empty;
        for (h.items.items) |i| if (i.table.len > 0 and i.table[0] != 0) try out.append(arena, i);
        return out.items;
    }

    /// Two calls outside each needed what the other holds; this one gives way.
    fn deadlocked() Problem {
        var p = Problem.framework(500, "internal", "Conflicting calls");
        p.detail = "another call holds records this one needs while it waits for this one; nothing was applied, retry with the same Idempotency-Key";
        p.retryable = true;
        return p;
    }

    /// The commit token in `body` is of a plan another subject made with a credential.
    fn othersPlan(app: *const App, arena: std.mem.Allocator, body: []const u8, req: Request) !bool {
        const Body = struct { commit_token: []const u8 };
        const in = std.json.parseFromSliceLeaky(Body, arena, body, .{ .allocate = .alloc_always }) catch return false; // refused by commitLocked
        const plan = (try app.store.loadPlan(arena, in.commit_token)) orelse return false;
        return !mayRead(req, try app.ownerOf(arena, plan.op, plan.input, null));
    }

    /// `POST /op/{name}/commit`: apply exactly the planned writes, or 409/410.
    fn commitPlan(app: *const App, arena: std.mem.Allocator, body: []const u8, key: ?[]const u8, trace: []const u8, r: Route, req: Request) !Response {
        const caller = req.caller;
        const started = std.Io.Clock.real.now(app.io).nanoseconds;
        var rec: Recording = .{};
        const res = res: {
            app.lockForCall();
            defer app.unlockAfterCall();
            rec.budget = app.awaitBudget(r, caller);
            if (try app.overBudget(arena, r, caller, trace)) |refused| break :res refused;
            if (try app.othersPlan(arena, body, req)) {
                // As if there were no such plan: its answer is its caller's only.
                var p = Problem.framework(410, "plan_expired", "Commit token expired or already used");
                p.detail = "unknown commit token";
                p.next = try replan(arena, r.name);
                break :res try problemResponse(arena, trace, p);
            }
            break :res try app.charge(arena, r, caller, try app.commitLocked(arena, body, key, trace, r, &rec, false));
        };
        rec.subject = req.subject;
        app.record(arena, trace, r.name, "commit", body, key, started, res, rec, null);
        return res;
    }

    /// `in_job`: the commit runs as the job a commit of a job op queued; it applies the
    /// plan instead of queueing it again, even if the plan expired while queued, and
    /// finishes a run that a stopped process left behind.
    fn commitLocked(app: *const App, arena: std.mem.Allocator, body: []const u8, key: ?[]const u8, trace: []const u8, r: Route, rec: *Recording, in_job: bool) !Response {
        const Body = struct { commit_token: []const u8 };
        const in = std.json.parseFromSliceLeaky(Body, arena, body, .{ .allocate = .alloc_always }) catch {
            var p = Problem.framework(400, "invalid_input", "Commit body must be {\"commit_token\": \"ct_...\"}");
            p.path = "/commit_token";
            return problemResponse(arena, trace, p);
        };
        // A retried commit of a job op: the job it started, or the job's response.
        if (r.job and !in_job) if (try store_mod.jobForToken(app.store, arena, in.commit_token)) |j| {
            if (try jobReplay(arena, j, j.input_hash, trace)) |res| return res;
        };

        // Records of the plan that a call outside has claimed: wait, then check the plan.
        if (try app.store.loadPlan(arena, in.commit_token)) |p| if (p.externals.len == 0) {
            var none: claims_mod.Holder = .{};
            var free = false;
            while (!free) {
                free = true;
                for (p.writes) |w| {
                    const item: claims_mod.Item = .{ .table = w.table, .id = w.id };
                    if (app.store.claims.conflict(null, item) == null) continue;
                    app.waitForClaim(&none, item) catch |err| return app.refusedClaim(arena, trace, err, &none, item);
                    free = false; // another may have been claimed meanwhile
                }
            }
        };

        try app.store.begin();
        var done = false;
        defer if (!done) app.store.rollback();

        const expired = Problem.framework(410, "plan_expired", "Commit token expired or already used");
        const plan = (try app.store.loadPlan(arena, in.commit_token)) orelse {
            var p = expired;
            p.detail = "unknown commit token";
            p.next = try replan(arena, r.name);
            return problemResponse(arena, trace, p);
        };
        rec.input = plan.input;
        rec.plan_reads = plan.reads;
        if (!std.mem.eql(u8, plan.op, r.name)) {
            var p = Problem.framework(400, "invalid_input", "Commit token belongs to another operation");
            p.path = "/commit_token";
            p.detail = try std.fmt.allocPrint(arena, "this token was issued by \"{s}\"; POST it to /op/{s}/commit", .{ plan.op, plan.op });
            return problemResponse(arena, trace, p);
        }
        if (plan.used and in_job and !app.gates(r)) {
            // Only this job uses its plan, so an earlier run of it was cut short (the
            // process stopped) after marking the plan used: finish that run. A plan with
            // outside calls runs live again, with the same key for the service, unless
            // its response was stored; any other plan's writes were applied in the
            // transaction that marked it used, so only the answer is left.
            app.store.rollback();
            done = true;
            const plan_key = if (plan.idem_key.len > 0) plan.idem_key else null;
            if (plan.externals.len > 0) {
                const res = try app.execute(arena, r, .live, plan.input, plan_key, trace, null, null, null, rec);
                rec.input = plan.input;
                rec.plan_reads = plan.reads;
                return res;
            }
            return .{ .status = 200, .body = try okEnvelope(arena, trace, plan.data, null), .replayed = true };
        }
        if (plan.used and !in_job and plan.idem_key.len > 0 and std.mem.eql(u8, plan.idem_key, key orelse "")) {
            // The commit sent again with its key: its caller did not get the answer, and
            // must learn what became of it, or finish it when the server died during an
            // outside call. As with a live call's retry (contract section 6).
            app.store.rollback();
            done = true;
            if (app.gates(r)) return app.gate(arena, r, plan.input, plan.idem_key, trace, rec);
            if (try app.store.recall(arena, r.name, plan.idem_key)) |m| if (std.mem.eql(u8, m.input_hash, plan.input_hash))
                return .{ .status = m.status, .body = try retrace(arena, m.response, trace), .replayed = true };
            if (plan.externals.len > 0 and !r.job) {
                const res = try app.execute(arena, r, .live, plan.input, plan.idem_key, trace, null, null, null, rec);
                rec.input = plan.input;
                rec.plan_reads = plan.reads;
                return res;
            }
        }
        const migrated = plan.expires_ns < 0; // migrate.zig
        if (plan.used or migrated or (!in_job and std.Io.Clock.real.now(app.io).nanoseconds >= plan.expires_ns)) {
            var p = expired;
            p.detail = if (plan.used) "this plan was already committed" else if (migrated) "the stored records were migrated since the plan was made; nothing was applied" else "this plan expired";
            p.next = try replan(arena, r.name);
            return problemResponse(arena, trace, p);
        }
        if (!std.mem.eql(u8, plan.idem_key, key orelse "")) {
            var p = Problem.framework(400, "invalid_input", "Idempotency-Key differs from the plan's");
            p.detail = "commit with the same Idempotency-Key the plan was made with";
            return problemResponse(arena, trace, p);
        }
        for (plan.reads) |rd| {
            if (try app.store.version(rd.table, rd.id) != rd.version) {
                var p = Problem.framework(409, "plan_stale", "Data read by the plan changed");
                p.detail = try std.fmt.allocPrint(arena, "{s} {s} changed since the plan was made; nothing was applied", .{ rd.table, rd.id });
                p.next = try replan(arena, r.name);
                return problemResponse(arena, trace, p);
            }
        }
        if (app.gates(r)) {
            // The plan goes to a human; approving it runs the call with the plan's input.
            try app.store.markPlanUsed(in.commit_token);
            const res = try app.requestApproval(arena, r, plan.input, plan.idem_key, try store_mod.effectsOf(arena, plan.writes), trace, app.nowNs());
            try app.store.commit();
            done = true;
            return res;
        }
        if (r.job and !in_job) {
            // The plan is valid now; the job applies it (and checks it again) later.
            const res = try app.enqueueJob(arena, r.name, plan.input, plan.idem_key, in.commit_token, trace, app.nowNs());
            try app.store.commit();
            done = true;
            return res;
        }
        if (plan.externals.len > 0) {
            // The plan's outside calls were never made, so its writes cannot simply be
            // applied: the call runs live now, with the planned input, key and ids.
            try app.store.markPlanUsed(in.commit_token);
            try app.store.commit();
            done = true;
            const res = try app.execute(arena, r, .live, plan.input, if (plan.idem_key.len > 0) plan.idem_key else null, trace, null, null, null, rec);
            rec.input = plan.input;
            rec.plan_reads = plan.reads;
            return res;
        }
        for (plan.writes) |w| try app.store.apply(w);
        try app.store.markPlanUsed(in.commit_token);
        rec.effects = try store_mod.effectsOf(arena, plan.writes);

        const out = try okEnvelope(arena, trace, plan.data, null);
        if (plan.idem_key.len > 0 and r.idempotency_key_required)
            try app.store.remember(r.name, plan.idem_key, app.nowNs(), .{ .input_hash = plan.input_hash, .status = 200, .response = out });
        try app.store.commit();
        done = true;
        return .{ .status = 200, .body = out };
    }

    /// `record` for a caller that has the store lock and goes on with it.
    fn recordBetween(app: *const App, arena: std.mem.Allocator, trace: []const u8, op: []const u8, mode: []const u8, body: []const u8, key: ?[]const u8, started: i96, res: Response, rec: Recording) void {
        const measured = app.stopHold();
        app.store.mutex.unlock(app.io);
        app.record(arena, trace, op, mode, body, key, started, res, rec, null);
        app.store.mutex.lockUncancelable(app.io);
        app.goOn(measured);
    }

    /// Store the trace of one operation call. Called without the store lock, after the
    /// call's own transaction ended: writing out what a call read can take as long as
    /// reading it did, and only saving it needs the lock. A failure here is logged, never
    /// surfaced, because the call's outcome already stands.
    fn record(app: *const App, arena: std.mem.Allocator, trace: []const u8, op: []const u8, mode: []const u8, body_in: []const u8, key: ?[]const u8, started: i96, res_in: Response, rec_in: Recording, http: ?HttpCall) void {
        if (app.metrics) |m| {
            const how: metrics.Mode = if (rec_in.job_id != null) .job else std.meta.stringToEnum(metrics.Mode, mode) orelse .live;
            m.call(app.io, op, how, res_in.status, std.Io.Clock.real.now(app.io).nanoseconds - started);
        }
        if (!app.keepsTrace(op, res_in.status)) return;
        // Issued tokens never reach a trace; big inputs (uploads) are kept as a hash.
        var res = res_in;
        var rec = rec_in;
        var issued_to: []const u8 = "";
        var ignored: []const u8 = "";
        // A trace that would hold a credential is not kept at all.
        res.body = app.redact(arena, res.body, &issued_to) catch |e| return log.warn("trace {s} not recorded: {s}", .{ trace, @errorName(e) });
        const body = app.redact(arena, traceable(arena, body_in) catch body_in, &ignored) catch |e| return log.warn("trace {s} not recorded: {s}", .{ trace, @errorName(e) });
        if (rec.input) |in| rec.input = app.redact(arena, traceable(arena, in) catch in, &ignored) catch |e| return log.warn("trace {s} not recorded: {s}", .{ trace, @errorName(e) });
        if (rec.issued.len > 0) {
            const ext = arena.dupe(store_mod.ExternalCall, rec.externals) catch rec.externals;
            for (@constCast(ext)) |*e| if (std.mem.eql(u8, e.service, store_mod.credential_service)) {
                e.response = "\"<credential>\"";
            };
            rec.externals = ext;
        }
        const t: TraceInput = .{
            .http = http,
            .trace = trace,
            .op = op,
            .mode = mode,
            .body = body,
            .key = key,
            .started_ns = started,
            .ended_ns = std.Io.Clock.real.now(app.io).nanoseconds,
            .res = res,
            .rec = rec,
        };
        const doc = contractTraceJson(arena, t) catch |e| return log.warn("trace {s} not recorded: {s}", .{ trace, @errorName(e) });
        var read: usize = 0;
        for (rec.reads) |o| {
            if (o.record) |b| read += b.len;
            if (o.records) |all| for (all) |l| {
                read += l.record.len;
            };
        }
        const replay_doc = if (read > app.max_replay) "" else traceJson(arena, t) catch |e| return log.warn("trace {s} not recorded: {s}", .{ trace, @errorName(e) });
        var owner = app.ownerOf(arena, op, rec_in.input orelse body_in, rec_in.subject) catch |e| return log.warn("trace {s} not stored: {s}", .{ trace, @errorName(e) });
        // An anonymous call that answered a credential (a registration): its input and key
        // are all a retry needs to get the credential again, so the trace is its subject's.
        if (owner.len == 0) owner = issued_to;
        app.store.mutex.lockUncancelable(app.io);
        app.goOn(app.metrics != null);
        defer app.unlockAfterCall();
        app.store.saveTrace(trace, owner, doc, replay_doc) catch |e| log.warn("trace {s} not stored: {s}", .{ trace, @errorName(e) });
    }

    /// Whose a call of `op` is: the subject of the credential it came with, for ops with
    /// `Route.auth`, else "" (nobody's: whoever has the id may read its documents).
    /// `body` is the input as run, which names the subject (`caller_member`); `subject`
    /// is who sent a call that was refused before that.
    fn ownerOf(app: *const App, arena: std.mem.Allocator, op: []const u8, body: []const u8, subject: ?[]const u8) ![]const u8 {
        const r = app.findAny(op) orelse return "";
        if (r.auth == .none) return "";
        if (subject) |s| return s;
        const Member = struct { _caller: ?[]const u8 = null };
        const in = std.json.parseFromSliceLeaky(Member, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return "",
        };
        return in._caller orelse "";
    }

    /// Whether `req` may read a document that belongs to `owner` (`ownerOf`).
    fn mayRead(req: Request, owner: []const u8) bool {
        if (owner.len == 0) return true;
        return std.mem.eql(u8, req.subject orelse return false, owner);
    }

    /// A trace document for the operator, whoever's call it was; null when none is
    /// kept. Over HTTP a call made with a credential is shown to its caller only.
    pub fn traceDoc(app: *const App, arena: std.mem.Allocator, id: []const u8, want: Store.TraceDoc) !?[]const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        const t = (try app.store.loadTrace(arena, id, want)) orelse return null;
        return t.body;
    }

    /// Inputs larger than this are traced as `{"_elided": {"bytes", "sha256"}}` (an
    /// upload need not be kept once per call); such a call is not replayable.
    pub const trace_input_max = 64 << 10;

    fn traceable(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
        if (body.len <= trace_input_max) return body;
        return std.fmt.allocPrint(arena, "{{\"_elided\":{{\"bytes\":{d},\"sha256\":\"{s}\"}}}}", .{ body.len, try store_mod.hashHex(arena, body) });
    }

    fn subjectOf(app: *const App, arena: std.mem.Allocator, token: []const u8) !?[]const u8 {
        app.store.mutex.lockUncancelable(app.io);
        defer app.store.mutex.unlock(app.io);
        return app.store.subjectOf(arena, token);
    }

    /// `text` with "<credential>" for every valid credential in it: just issued, answered
    /// again to a retry, or sent as input. `subject` becomes the last one's subject.
    fn redact(app: *const App, arena: std.mem.Allocator, text: []const u8, subject: *[]const u8) ![]const u8 {
        const token_len = 64; // Tx.issueCredential: 32 bytes as lowercase hex
        var out: std.ArrayList(u8) = .empty;
        var kept: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const from = i;
            while (i < text.len and switch (text[i]) {
                '0'...'9', 'a'...'f' => true,
                else => false,
            }) i += 1;
            if (i - from == token_len) if (try app.subjectOf(arena, text[from..i])) |s| {
                subject.* = s;
                try out.appendSlice(arena, text[kept..from]);
                try out.appendSlice(arena, "<credential>");
                kept = i;
            };
            if (i == from) i += 1;
        }
        if (kept == 0) return text;
        try out.appendSlice(arena, text[kept..]);
        return out.items;
    }

    fn randomHex(app: *const App, arena: std.mem.Allocator, comptime n: usize) ![]const u8 {
        var bytes: [n]u8 = undefined;
        app.io.random(&bytes);
        return std.fmt.allocPrint(arena, "{x}", .{&bytes});
    }

    /// GET discovery documents; null when `path` is not one.
    fn document(app: *const App, arena: std.mem.Allocator, req: Request, trace: []const u8) !?Response {
        const path = req.path;
        const d = app.docs;
        if (std.mem.eql(u8, path, "/openapi.json")) return .{ .status = 200, .body = d.openapi };
        if (std.mem.eql(u8, path, "/llms.txt")) return .{ .status = 200, .body = d.llms, .content_type = "text/plain; charset=utf-8" };
        if (std.mem.eql(u8, path, "/.well-known/agent-card.json")) return .{ .status = 200, .body = d.agent_card };
        if (std.mem.eql(u8, path, "/_agent/ops")) return .{ .status = 200, .body = d.ops_index };
        const trace_prefix = "/_agent/trace/";
        if (std.mem.startsWith(u8, path, trace_prefix)) {
            var id = path[trace_prefix.len..];
            const want: Store.TraceDoc = if (std.mem.endsWith(u8, id, "/replay")) .replay else .contract;
            if (want == .replay) id = id[0 .. id.len - "/replay".len];
            app.store.mutex.lockUncancelable(app.io);
            const found = app.store.loadTrace(arena, id, want);
            app.store.mutex.unlock(app.io);
            // Someone else's trace answers like one that does not exist.
            if (try found) |t| if (mayRead(req, t.owner)) return .{ .status = 200, .body = t.body };
            if (want == .contract and app.tracesPartly()) {
                var p = Problem.framework(404, "trace_not_kept", "No such trace kept");
                p.detail = try std.fmt.allocPrint(arena, "this server keeps traces of {s} only (ServeOptions.trace); a call it does not keep still answers X-Trace-Id", .{switch (app.trace) {
                    .all => "most calls",
                    .writes => "writes and failures",
                    .errors => "failures",
                }});
                return try problemResponse(arena, trace, p);
            }
            var p = Problem.framework(404, "trace_not_found", "No such trace");
            p.detail = "traces are kept for operation calls (POST /op/..., MCP tools/call), the most recent 10000; /replay exists only for calls whose handler ran and read no more than ServeOptions.max_replay; a call made with a credential is shown only to the same caller";
            return try problemResponse(arena, trace, p);
        }
        const jobs_prefix = "/_agent/jobs/";
        if (std.mem.startsWith(u8, path, jobs_prefix)) {
            const id = path[jobs_prefix.len..];
            if (try app.jobAs(arena, id, req)) |doc| {
                if (req.event_stream) return .{ .status = 200, .body = "", .content_type = "text/event-stream", .job_stream = id };
                return .{ .status = 200, .body = doc };
            }
            var p = Problem.framework(404, "job_not_found", "No such job");
            p.detail = "job ids come from the `job` URL of a 202 job_started response; a job started with a credential is shown only to the same caller";
            return try problemResponse(arena, trace, p);
        }
        const approvals_prefix = "/_agent/approvals/";
        if (std.mem.startsWith(u8, path, approvals_prefix)) {
            if (try app.approvalAs(arena, path[approvals_prefix.len..], req)) |doc| return .{ .status = 200, .body = doc };
            var p = Problem.framework(404, "approval_not_found", "No such approval");
            p.detail = "approval ids come from the `approval` URL of a 202 approval_required response; one requested with a credential is shown only to the same caller";
            return try problemResponse(arena, trace, p);
        }
        const prefix = "/_agent/ops/";
        if (std.mem.startsWith(u8, path, prefix)) {
            const name = path[prefix.len..];
            for (d.descriptors) |desc| {
                if (std.mem.eql(u8, desc.name, name)) return .{ .status = 200, .body = desc.json };
            }
            var p = Problem.framework(404, "unknown_op", "Unknown operation");
            p.detail = try std.fmt.allocPrint(arena, "no operation named \"{s}\"", .{name});
            p.next = try app.closeNames(arena, name);
            return try problemResponse(arena, trace, p);
        }
        return null;
    }

    /// The route named `name`, if served.
    /// Live-channel and scheduled ops are not found: they are not called this way.
    pub fn find(app: *const App, name: []const u8) ?Route {
        for (app.routes) |r| if (!r.internal() and std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    /// The route named `name`, live-channel ops included.
    pub fn findAny(app: *const App, name: []const u8) ?Route {
        for (app.routes) |r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    const Aside = struct { tx: Tx, outcome: Outcome };

    /// Run a handler that only reads on a connection of its own, without the store lock
    /// (`Store.openReaders`). Null: it has to run with the lock, because there is no such
    /// connection or because it needs what one cannot do.
    fn aside(app: *const App, arena: std.mem.Allocator, r: Route, body: []const u8, key: ?[]const u8, seed: []const u8, now: i64, job_id: ?[]const u8) ?Aside {
        const reader = app.store.acquireReader(app.io) orelse return null;
        defer app.store.releaseReader(app.io, reader);
        reader.begin() catch return null;
        defer reader.rollback();
        var tx: Tx = .{ .store = reader, .arena = arena, .mode = .live, .op = r.name, .id_seed = seed, .now_ns = now, .externals = app.externals, .io = app.io, .job_id = job_id };
        const call: Call = .{ .arena = arena, .mode = .live, .body = body, .idempotency_key = key, .now_ns = now, .tx = &tx };
        const outcome = r.call(&call);
        if (tx.halted != null) return null;
        tx.store = app.store;
        return .{ .tx = tx, .outcome = outcome };
    }

    /// `execute` for a read with nothing to look up or store, without the store lock.
    fn readAside(app: *const App, arena: std.mem.Allocator, r: Route, body: []const u8, key: ?[]const u8, trace: []const u8, rec: *Recording) !?Response {
        if (!r.reads_only) return null;
        const now = app.nowNs();
        const a = app.aside(arena, r, body, key, key orelse try app.randomHex(arena, 16), now, null) orelse return null;
        rec.* = .{ .id_seed = a.tx.id_seed, .now_ns = now, .reads = a.tx.observed.items, .executed = true, .externals = a.tx.calls.items };
        switch (a.outcome) {
            .err => |p| return try problemResponse(arena, trace, p),
            .ok => |ok| {
                app.deliver(a.tx.notices.items);
                return .{ .status = 200, .body = try okEnvelopeCursor(arena, trace, ok.data, null, ok.next_cursor) };
            },
        }
    }

    /// Whether a call of `op` that answered `status` keeps its trace (`TraceMode`).
    pub fn keepsTrace(app: *const App, op: []const u8, status: u16) bool {
        const r = app.findAny(op);
        const mode = if (r) |x| x.trace orelse app.trace else app.trace;
        return switch (mode) {
            .all => true,
            .writes => status >= 400 or (if (r) |x| x.idempotency_key_required else true),
            .errors => status >= 400,
        };
    }

    /// Whether some call may go untraced (`ServeOptions.trace`, `Route.trace`).
    fn tracesPartly(app: *const App) bool {
        if (app.trace != .all) return true;
        for (app.routes) |r| if (r.trace) |t| if (t != .all) return true;
        return false;
    }

    /// Up to three operation names that are probably what the caller meant.
    pub fn closeNames(app: *const App, arena: std.mem.Allocator, name: []const u8) ![]const Next {
        var out: std.ArrayList(Next) = .empty;
        const resource = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
        for (app.routes) |r| {
            if (out.items.len == 3) break;
            // Live-channel commands and scheduled ops cannot be called: never suggest one.
            if (r.internal()) continue;
            const same_resource = resource.len > 0 and std.mem.startsWith(u8, r.name, resource) and
                r.name.len > resource.len and r.name[resource.len] == '.';
            if (same_resource or editDistanceAtMost(name, r.name, 3)) {
                try out.append(arena, .{ .op = r.name, .why = "closest existing operation" });
            }
        }
        return out.items;
    }

    const trace_len = 3 + 16;

    fn newTraceId(app: *const App, buf: *[trace_len]u8) []const u8 {
        var bytes: [8]u8 = undefined;
        app.io.random(&bytes);
        buf[0..3].* = "tr_".*;
        _ = std.fmt.bufPrint(buf[3..], "{x}", .{&bytes}) catch unreachable;
        return buf;
    }
};

/// What replaying a trace produced.
pub const Replayed = struct {
    /// The replayed decision equals the recorded one.
    same: bool,
    /// Both decisions as JSON, for a failure message.
    recorded: []const u8,
    replayed: []const u8,
};

pub const ReplayError = error{ NotReplayable, UnknownOp, BadTrace };

/// Replay trace document `trace_json` (from `GET /_agent/trace/{id}`) against `routes`:
/// a fresh in-memory store holds exactly the records the trace says the call read, the
/// call runs again with the recorded input, mode, Idempotency-Key and id seed, and the
/// new decision is compared with the recorded one (contract §9). Run it on a
/// simulated `Io` (`Sim`) to keep tokens and timestamps deterministic.
pub fn replay(io: std.Io, routes: []const Route, arena: std.mem.Allocator, trace_json: []const u8) !Replayed {
    const t = (std.json.parseFromSliceLeaky(std.json.Value, arena, trace_json, .{}) catch return error.BadTrace).object;
    if (!(t.get("replayable") orelse return error.BadTrace).bool) return error.NotReplayable;
    const probe: App = .{ .io = io, .routes = routes, .store = undefined };
    const r = probe.findAny(t.get("op").?.string) orelse return error.UnknownOp;
    const mode = std.meta.stringToEnum(Mode, t.get("mode").?.string) orelse return error.NotReplayable;

    var store = try Store.open(":memory:");
    defer store.close();
    for (t.get("reads").?.array.items) |rv| {
        const rd = rv.object;
        const table = rd.get("table").?.string;
        if (rd.get("records")) |list| {
            for (list.array.items) |item| {
                const o = item.object;
                try store.seed(table, o.get("id").?.string, o.get("version").?.integer, try std.json.Stringify.valueAlloc(arena, o.get("record").?, .{}));
            }
        } else if (rd.get("record")) |rec| {
            if (rec != .null) try store.seed(table, rd.get("id").?.string, rd.get("version").?.integer, try std.json.Stringify.valueAlloc(arena, rec, .{}));
        }
    }

    const body = if (t.get("input_raw")) |raw| raw.string else try std.json.Stringify.valueAlloc(arena, t.get("input").?, .{});
    const key: ?[]const u8 = if (t.get("idempotency_key")) |k| (if (k == .string) k.string else null) else null;
    const seed: ?[]const u8 = if (t.get("id_seed")) |k| (if (k == .string) k.string else null) else null;
    const app: App = .{ .io = io, .routes = routes, .store = &store };
    var rec: App.Recording = .{};
    const now: ?i64 = if (t.get("now_ns")) |n| (if (n == .integer) n.integer else null) else null;
    const recorded_externals: []const store_mod.ExternalCall = if (t.get("externals")) |e|
        std.json.parseFromValueLeaky([]const store_mod.ExternalCall, arena, e, .{}) catch return error.BadTrace
    else
        &.{};
    const res = try app.execute(arena, r, mode, body, key, t.get("trace").?.string, seed orelse "", now, recorded_externals, &rec);

    const opts: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };
    var got = try decisionOf(arena, res);
    got.replayed = null;
    const recorded = try std.json.Stringify.valueAlloc(arena, t.get("decision").?, opts);
    const replayed = try std.json.Stringify.valueAlloc(arena, got, opts);
    return .{ .same = std.mem.eql(u8, recorded, replayed), .recorded = recorded, .replayed = replayed };
}

const log = std.log.scoped(.bifrost);

const TraceInput = struct {
    trace: []const u8,
    op: []const u8,
    mode: []const u8,
    body: []const u8,
    key: ?[]const u8,
    started_ns: i96,
    ended_ns: i96,
    res: Response,
    rec: App.Recording,
    /// Set for a call through a REST binding.
    http: ?App.HttpCall = null,
};

/// The replay record of a call, served at `/_agent/trace/{id}/replay` and read by
/// `replay`: `{trace, op, mode, input, idempotency_key,
/// id_seed, now_ns, replayable, reads, externals?, decision, effects, started_at,
/// duration_ms}`. `externals` lists the outside calls made, `{service, request,
/// response}`, in order; replay hands the responses back instead of calling.
/// `now_ns` is the clock the handler saw (`Call.now_ns`); records without it replay on
/// the replaying `Io`'s clock.
/// `input` is the request body as JSON, or `input_raw` (a string) when it is not JSON.
/// `decision` is `{status, ok, data}` or `{status, ok, code}`, plus `replayed` for an
/// idempotent replay.
fn traceJson(arena: std.mem.Allocator, t: TraceInput) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var w: std.json.Stringify = .{ .writer = &aw.writer, .options = .{ .emit_null_optional_fields = false } };
    try w.beginObject();
    try w.objectField("trace");
    try w.write(t.trace);
    try w.objectField("op");
    try w.write(t.op);
    try w.objectField("mode");
    try w.write(t.mode);
    if (t.http) |h| {
        try w.objectField("http");
        try w.write(h);
    }
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, t.body, .{})) |v| {
        try w.objectField("input");
        try w.write(v);
    } else |_| {
        try w.objectField("input_raw");
        try w.write(t.body);
    }
    try w.objectField("idempotency_key");
    try w.write(t.key);
    try w.objectField("id_seed");
    try w.write(t.rec.id_seed);
    if (t.rec.now_ns) |n| {
        try w.objectField("now_ns");
        try w.write(n);
    }
    try w.objectField("replayable");
    try w.write(t.rec.executed and !std.mem.eql(u8, t.mode, "commit"));
    try w.objectField("reads");
    try w.write(t.rec.reads);
    if (t.rec.externals.len > 0) {
        try w.objectField("externals");
        try w.write(t.rec.externals);
    }
    try w.objectField("decision");
    try w.write(try decisionOf(arena, t.res));
    try w.objectField("effects");
    try w.write(t.rec.effects);
    try w.objectField("started_at");
    try w.write(try rfc3339(arena, @intCast(t.started_ns)));
    try w.objectField("duration_ms");
    try w.write(@divFloor(@max(0, t.ended_ns - t.started_ns), std.time.ns_per_ms));
    try w.endObject();
    return aw.written();
}

/// `envelope` with `cost: {units, remaining}` (contract section 3); `remaining` only
/// under a budget.
fn withCost(arena: std.mem.Allocator, envelope: []const u8, units: u32, remaining: ?u32) ![]const u8 {
    var v = try std.json.parseFromSliceLeaky(std.json.Value, arena, envelope, .{});
    var cost: std.json.ObjectMap = .empty;
    try cost.put(arena, "units", .{ .integer = units });
    if (remaining) |left| try cost.put(arena, "remaining", .{ .integer = left });
    try v.object.put(arena, "cost", .{ .object = cost });
    return std.json.Stringify.valueAlloc(arena, v, .{});
}

/// `envelope` with its `trace` member set to `trace`; for a stored response replayed
/// under a new request (contract section 6).
fn retrace(arena: std.mem.Allocator, envelope: []const u8, trace: []const u8) ![]const u8 {
    var v = try std.json.parseFromSliceLeaky(std.json.Value, arena, envelope, .{});
    try v.object.put(arena, "trace", .{ .string = trace });
    return std.json.Stringify.valueAlloc(arena, v, .{});
}

/// One read in the contract's trace document.
const ContractRead = struct { target: []const u8, key: []const u8, version: ?i64 };

/// The contract's view of what a call read: `{target, key, version}`, version null when
/// the record was absent. A list read contributes one entry per record it returned
/// (`key` "*" and version null when it returned none).
fn contractReads(arena: std.mem.Allocator, rec: App.Recording) ![]const ContractRead {
    var out: std.ArrayList(ContractRead) = .empty;
    for (rec.plan_reads) |r| try out.append(arena, .{ .target = r.table, .key = r.id, .version = if (r.version == 0) null else r.version });
    for (rec.reads) |o| switch (o.kind) {
        .get => try out.append(arena, .{ .target = o.table, .key = o.id orelse "", .version = if (o.record == null) null else o.version }),
        .list => {
            const rows = o.records orelse &.{};
            if (rows.len == 0) try out.append(arena, .{ .target = o.table, .key = "*", .version = null });
            for (rows) |l| try out.append(arena, .{ .target = o.table, .key = l.id, .version = l.version });
        },
    };
    return out.items;
}

/// The trace document of contract section 9 (schemas/trace.schema.json): `{id, op,
/// mode (call|plan|commit), input, reads, decision {outcome, status, code?}, effects,
/// started_at, duration_ms}`. The replay record (`traceJson`) is kept beside it.
fn contractTraceJson(arena: std.mem.Allocator, t: TraceInput) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    var w: std.json.Stringify = .{ .writer = &aw.writer };
    try w.beginObject();
    try w.objectField("id");
    try w.write(t.trace);
    try w.objectField("op");
    try w.write(t.op);
    try w.objectField("mode");
    try w.write(if (std.mem.eql(u8, t.mode, "live")) "call" else t.mode);
    if (t.http) |h| {
        try w.objectField("http");
        try w.write(h);
    }
    try w.objectField("input");
    const input = t.rec.input orelse t.body;
    if (std.json.parseFromSliceLeaky(std.json.Value, arena, input, .{})) |v| try w.write(v) else |_| try w.write(input);
    try w.objectField("reads");
    try w.write(try contractReads(arena, t.rec));
    try w.objectField("decision");
    try w.beginObject();
    const env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, t.res.body, .{})).object;
    const ok = env.get("ok").?.bool;
    const code: ?[]const u8 = if (ok) null else env.get("error").?.object.get("code").?.string;
    const outcome = if (t.res.replayed)
        "replayed"
    else if (code != null and std.mem.eql(u8, code.?, "approval_required"))
        "approval_required"
    else if (code != null and std.mem.eql(u8, code.?, "job_started"))
        "job_started"
    else if (ok) "ok" else "error";
    try w.objectField("outcome");
    try w.write(outcome);
    try w.objectField("status");
    try w.write(t.res.status);
    if (code != null and std.mem.eql(u8, outcome, "error")) {
        try w.objectField("code");
        try w.write(code.?);
    }
    try w.endObject();
    try w.objectField("effects");
    try w.write(t.rec.effects);
    try w.objectField("started_at");
    try w.write(try rfc3339(arena, @intCast(t.started_ns)));
    try w.objectField("duration_ms");
    try w.write(@divFloor(@max(0, t.ended_ns - t.started_ns), std.time.ns_per_ms));
    try w.endObject();
    return aw.written();
}

/// The decision a response carries: what replay must reproduce.
pub const Decision = struct {
    status: u16,
    ok: bool,
    data: ?std.json.Value = null,
    code: ?[]const u8 = null,
    replayed: ?bool = null,
};

pub fn decisionOf(arena: std.mem.Allocator, res: Response) !Decision {
    const env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{})).object;
    const ok = env.get("ok").?.bool;
    return .{
        .status = res.status,
        .ok = ok,
        .data = if (ok) env.get("data") else null,
        .code = if (ok) null else env.get("error").?.object.get("code").?.string,
        .replayed = if (res.replayed) true else null,
    };
}

fn keyReused(op: []const u8) Problem {
    var p = Problem.framework(422, "idempotency_key_reused", "Idempotency-Key reused with a different body");
    p.detail = "this key was already used for a different request to this operation; use a new key";
    _ = op;
    return p;
}

fn replan(arena: std.mem.Allocator, op: []const u8) ![]const Next {
    const hints = try arena.alloc(Next, 1);
    hints[0] = .{ .op = op, .why = "plan again with ?mode=plan, then commit the new token" };
    return hints;
}

/// `2026-12-15T12:05:00Z` for a Unix time in nanoseconds.
fn rfc3339(arena: std.mem.Allocator, ns: i64) ![]const u8 {
    const es: std.time.epoch.EpochSeconds = .{ .secs = @intCast(@divFloor(ns, std.time.ns_per_s)) };
    const yd = es.getEpochDay().calculateYearDay();
    const md = yd.calculateMonthDay();
    const ds = es.getDaySeconds();
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", .{
        yd.year, md.month.numeric(), md.day_index + 1, ds.getHoursIntoDay(), ds.getMinutesIntoHour(), ds.getSecondsIntoMinute(),
    });
}

const oom_body =
    \\{"ok":false,"trace":"tr_unavailable","error":{"type":"urn:agent-contract:internal","code":"internal","title":"Out of memory","retryable":true,"next":[]}}
;

/// The value of query parameter `name`, percent-decoded, or null.
fn queryParam(arena: std.mem.Allocator, query: []const u8, name: []const u8) !?[]const u8 {
    var it = std.mem.splitScalar(u8, query, '&');
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], name)) continue;
        const raw = try arena.dupe(u8, pair[eq + 1 ..]);
        for (raw) |*c| if (c.* == '+') {
            c.* = ' ';
        };
        return std.Uri.percentDecodeInPlace(raw);
    }
    return null;
}

/// Apply the caller's response-size controls to a successful `/op` envelope (contract
/// section 7): `?fields=a,b.c` keeps only the named members of `data` (dotted names
/// reach into objects), and `X-Agent-Budget` trims `data` until the envelope's
/// estimated size (4 bytes a token) fits, setting `truncated: true`. Lists are cut from
/// the end, largest first; then long strings are shortened. Errors pass unchanged.
fn shape(arena: std.mem.Allocator, req: Request, res: Response) !Response {
    const fields = try queryParam(arena, req.query, "fields");
    if (fields == null and req.budget == null) return res;
    if (res.status != 200) return res;
    var env = std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{}) catch return res;
    if (env != .object or env.object.get("ok") == null or env.object.get("ok").? != .bool or !env.object.get("ok").?.bool) return res;
    const data = env.object.getPtr("data") orelse return res;
    if (fields) |list| data.* = try selectFields(arena, data.*, list);
    if (req.budget) |budget| {
        if (try trimToBudget(arena, &env, data, budget *| 4)) try env.object.put(arena, "truncated", .{ .bool = true });
    }
    var out = res;
    out.body = try std.json.Stringify.valueAlloc(arena, env, .{});
    return out;
}

fn selectFields(arena: std.mem.Allocator, data: std.json.Value, list: []const u8) !std.json.Value {
    if (data != .object) return data;
    var out: std.json.ObjectMap = .empty;
    var it = std.mem.splitScalar(u8, list, ',');
    while (it.next()) |raw| {
        const path = std.mem.trim(u8, raw, " ");
        if (path.len == 0) continue;
        try copyPath(arena, data.object, &out, path);
    }
    return .{ .object = out };
}

fn copyPath(arena: std.mem.Allocator, from: std.json.ObjectMap, to: *std.json.ObjectMap, path: []const u8) !void {
    const dot = std.mem.indexOfScalar(u8, path, '.');
    const head = path[0 .. dot orelse path.len];
    const v = from.get(head) orelse return;
    if (dot == null or v != .object) {
        try to.put(arena, head, v);
        return;
    }
    const sub = to.getPtr(head) orelse blk: {
        try to.put(arena, head, .{ .object = .empty });
        break :blk to.getPtr(head).?;
    };
    if (sub.* != .object) return; // already copied whole
    try copyPath(arena, v.object, &sub.object, path[dot.? + 1 ..]);
}

fn jsonLen(arena: std.mem.Allocator, v: std.json.Value) !usize {
    return (try std.json.Stringify.valueAlloc(arena, v, .{})).len;
}

/// The longest array (by serialised size) inside `v` that still has items.
fn largestArray(arena: std.mem.Allocator, v: *std.json.Value, best: *?*std.json.Value, best_len: *usize) !void {
    switch (v.*) {
        .array => |*a| {
            if (a.items.len > 0) {
                const n = try jsonLen(arena, v.*);
                if (n > best_len.*) {
                    best.* = v;
                    best_len.* = n;
                }
            }
            for (a.items) |*item| try largestArray(arena, item, best, best_len);
        },
        .object => |*o| for (o.values()) |*item| try largestArray(arena, item, best, best_len),
        else => {},
    }
}

fn longestString(v: *std.json.Value, best: *?*std.json.Value, min: usize) void {
    switch (v.*) {
        .string => |str| if (str.len > min and (best.* == null or str.len > best.*.?.string.len)) {
            best.* = v;
        },
        .array => |*a| for (a.items) |*item| longestString(item, best, min),
        .object => |*o| for (o.values()) |*item| longestString(item, best, min),
        else => {},
    }
}

/// Trim `data` inside `env` until `env` serialises to at most `max_bytes`; true when
/// anything was cut.
fn trimToBudget(arena: std.mem.Allocator, env: *std.json.Value, data: *std.json.Value, max_bytes: usize) !bool {
    const keep_chars = 32;
    var cut = false;
    while (try jsonLen(arena, env.*) > max_bytes) {
        var arr: ?*std.json.Value = null;
        var arr_len: usize = 0;
        try largestArray(arena, data, &arr, &arr_len);
        if (arr) |a| {
            a.array.shrinkRetainingCapacity(a.array.items.len / 2);
            cut = true;
            continue;
        }
        var str: ?*std.json.Value = null;
        longestString(data, &str, keep_chars + 3);
        if (str) |sv| {
            const old = sv.string;
            const keep = @max(keep_chars, old.len / 2);
            var end = keep;
            while (end > 0 and (old[end] & 0xC0) == 0x80) end -= 1; // UTF-8 boundary
            sv.* = .{ .string = try std.mem.concat(arena, u8, &.{ old[0..end], "..." }) };
            cut = true;
            continue;
        }
        break; // nothing left to cut: the envelope itself exceeds the budget
    }
    return cut;
}

/// 401 `unauthorized`, saying whether a credential came and was refused.
fn unauthorized(req: Request) Problem {
    var p = Problem.framework(401, "unauthorized", "Authentication required");
    p.detail = if (req.credential_refused) "the credential is unknown or revoked" else "send Authorization: Bearer <token>";
    return p;
}

/// The idempotency hash of an input: its JSON text without the host's `_request`
/// member (always the last), so the client's address does not count.
pub fn inputHash(arena: std.mem.Allocator, body: []const u8) ![]const u8 {
    const marker = "\"" ++ request_member ++ "\":";
    const i = std.mem.lastIndexOf(u8, body, marker) orelse return store_mod.hashHex(arena, body);
    var start = i;
    while (start > 0 and (body[start - 1] == ' ' or body[start - 1] == ',')) start -= 1;
    return store_mod.hashHex(arena, try std.mem.concat(arena, u8, &.{ body[0..start], "}" }));
}

/// Header `name` (lowercase) of `req`, trimmed; null when absent, empty or when the
/// transport offers no headers.
pub fn headerOf(req: Request, name: []const u8) ?[]const u8 {
    const h = req.headers orelse return null;
    const v = std.mem.trim(u8, h.get(h.ctx, name) orelse return null, " \t");
    return if (v.len == 0) null else v;
}

fn preflight(arena: std.mem.Allocator, c: Cors, origin: []const u8) !Response {
    const hs = try arena.dupe(Header, &.{
        .{ .name = "Access-Control-Allow-Origin", .value = origin },
        .{ .name = "Access-Control-Allow-Methods", .value = c.methods },
        .{ .name = "Access-Control-Allow-Headers", .value = c.headers },
        .{ .name = "Access-Control-Max-Age", .value = try std.fmt.allocPrint(arena, "{d}", .{c.max_age}) },
        .{ .name = "Vary", .value = "Origin" },
    });
    return .{ .status = 204, .body = "", .headers = hs };
}

fn withCors(arena: std.mem.Allocator, res: Response, c: Cors, origin: []const u8) !Response {
    var out = res;
    const hs = try arena.alloc(Header, res.headers.len + 3);
    @memcpy(hs[0..res.headers.len], res.headers);
    hs[res.headers.len] = .{ .name = "Access-Control-Allow-Origin", .value = origin };
    hs[res.headers.len + 1] = .{ .name = "Access-Control-Expose-Headers", .value = c.expose };
    hs[res.headers.len + 2] = .{ .name = "Vary", .value = "Origin" };
    out.headers = hs;
    return out;
}

fn parseMode(query: []const u8) ?Mode {
    var it = std.mem.splitScalar(u8, query, '&');
    var mode: Mode = .live;
    while (it.next()) |pair| {
        const eq = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        if (!std.mem.eql(u8, pair[0..eq], "mode")) continue;
        mode = std.meta.stringToEnum(Mode, pair[eq + 1 ..]) orelse return null;
    }
    return mode;
}

pub fn okEnvelope(arena: std.mem.Allocator, trace: []const u8, data: []const u8, plan: ?[]const u8) ![]const u8 {
    return okEnvelopeCursor(arena, trace, data, plan, null);
}

/// `okEnvelope` with `next_cursor` for a list that has more items.
pub fn okEnvelopeCursor(arena: std.mem.Allocator, trace: []const u8, data: []const u8, plan: ?[]const u8, next_cursor: ?[]const u8) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"ok\":true,\"data\":");
    try w.writeAll(data);
    if (plan) |p| {
        try w.writeAll(",\"plan\":");
        try w.writeAll(p);
    }
    if (next_cursor) |c| {
        try w.writeAll(",\"next_cursor\":");
        try std.json.Stringify.value(c, .{}, w);
    }
    try w.writeAll(",\"trace\":");
    try std.json.Stringify.value(trace, .{}, w);
    try w.writeAll(",\"truncated\":false}");
    return aw.written();
}

/// `stored` status, or `expired` for a pending approval past its deadline.
fn approvalStatus(a: store_mod.Approval, now: i64) []const u8 {
    if (App.isUnderWay(a)) return "pending"; // until the call has ended (contract 2.2)
    if (std.mem.eql(u8, a.status, "pending") and now >= a.expires_ns) return "expired";
    return a.status;
}

/// 202 `approval_required` with the approval's URL in `approval` (contract 2.2).
fn approvalResponse(arena: std.mem.Allocator, trace: []const u8, id: []const u8) !Response {
    var p = Problem.framework(202, "approval_required", "A human must approve this call");
    p.detail = "nothing was applied; GET the approval URL until its status is approved (its response holds the result), rejected or expired; retrying with the same Idempotency-Key returns this approval or, once approved, the result";
    const res = try problemResponse(arena, trace, p);
    const url = try std.fmt.allocPrint(arena, "/_agent/approvals/{s}", .{id});
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.writeAll(res.body[0 .. res.body.len - 1]);
    try aw.writer.writeAll(",\"approval\":");
    try std.json.Stringify.value(url, .{}, &aw.writer);
    try aw.writer.writeAll("}");
    return .{ .status = 202, .body = aw.written() };
}

/// 202 `job_started` with the job's URL in `job` (contract 2.1).
fn jobResponse(arena: std.mem.Allocator, trace: []const u8, id: []const u8) !Response {
    var p = Problem.framework(202, "job_started", "The call runs as a job");
    p.detail = "the operation runs in the background; GET the job URL (or stream it with Accept: text/event-stream) until its status is succeeded or failed, when its response holds the result; retrying with the same Idempotency-Key returns this job or, once it ended, its response";
    const res = try problemResponse(arena, trace, p);
    const url = try std.fmt.allocPrint(arena, "/_agent/jobs/{s}", .{id});
    var aw: std.Io.Writer.Allocating = .init(arena);
    try aw.writer.writeAll(res.body[0 .. res.body.len - 1]);
    try aw.writer.writeAll(",\"job\":");
    try std.json.Stringify.value(url, .{}, &aw.writer);
    try aw.writer.writeAll("}");
    return .{ .status = 202, .body = aw.written() };
}

/// The answer to a retry of the call that started job `j`: 422 for different input, 202
/// with the same job URL while it runs, the job's response once it ended; null for a
/// cancelled job (the retry starts a new one).
fn jobReplay(arena: std.mem.Allocator, j: store_mod.Job, input_hash: []const u8, trace: []const u8) !?Response {
    if (std.mem.eql(u8, j.status, "cancelled")) return null;
    if (!std.mem.eql(u8, j.input_hash, input_hash)) return try problemResponse(arena, trace, keyReused(j.op));
    if (j.response) |body| return .{ .status = j.response_status, .body = try retrace(arena, body, trace), .replayed = true };
    var res = try jobResponse(arena, trace, j.id);
    res.replayed = true;
    return res;
}

fn jobEnded(status: []const u8) bool {
    return std.mem.eql(u8, status, "succeeded") or std.mem.eql(u8, status, "failed") or std.mem.eql(u8, status, "cancelled");
}

/// The job document (contract schema job.schema.json).
fn jobJson(arena: std.mem.Allocator, j: store_mod.Job) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"id\":");
    try std.json.Stringify.value(j.id, .{}, w);
    try w.writeAll(",\"op\":");
    try std.json.Stringify.value(j.op, .{}, w);
    try w.writeAll(",\"status\":");
    try std.json.Stringify.value(j.status, .{}, w);
    try w.writeAll(",\"created_at\":");
    try std.json.Stringify.value(try rfc3339(arena, j.created_ns), .{}, w);
    try w.writeAll(",\"updated_at\":");
    try std.json.Stringify.value(try rfc3339(arena, j.updated_ns), .{}, w);
    try w.writeAll(",\"trace\":");
    try std.json.Stringify.value(j.trace, .{}, w);
    const ended = std.mem.eql(u8, j.status, "succeeded") or std.mem.eql(u8, j.status, "failed");
    if (ended) if (j.response) |res| {
        try w.writeAll(",\"response\":");
        try w.writeAll(res);
    };
    try w.writeAll("}");
    return aw.written();
}

/// The document of a job being run, from `Store.running`, with its progress if any.
fn runningJson(arena: std.mem.Allocator, j: store_mod.RunningJob) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"id\":");
    try std.json.Stringify.value(j.id, .{}, w);
    try w.writeAll(",\"op\":");
    try std.json.Stringify.value(j.op, .{}, w);
    try w.writeAll(",\"status\":\"running\",\"created_at\":");
    try std.json.Stringify.value(try rfc3339(arena, j.created_ns), .{}, w);
    try w.writeAll(",\"updated_at\":");
    try std.json.Stringify.value(try rfc3339(arena, j.updated_ns), .{}, w);
    try w.writeAll(",\"trace\":");
    try std.json.Stringify.value(j.trace, .{}, w);
    if (j.progress) |p| {
        try w.print(",\"progress\":{{\"done\":{d}", .{p.done});
        if (p.total) |t| try w.print(",\"total\":{d}", .{t});
        if (p.message.len > 0) {
            try w.writeAll(",\"message\":");
            try std.json.Stringify.value(p.message, .{}, w);
        }
        try w.writeAll("}");
    }
    try w.writeAll("}");
    return aw.written();
}

/// The approval document (contract schema approval.schema.json).
fn approvalJson(arena: std.mem.Allocator, a: store_mod.Approval, now: i64) ![]const u8 {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    const status = approvalStatus(a, now);
    try w.writeAll("{\"id\":");
    try std.json.Stringify.value(a.id, .{}, w);
    try w.writeAll(",\"op\":");
    try std.json.Stringify.value(a.op, .{}, w);
    try w.writeAll(",\"status\":");
    try std.json.Stringify.value(status, .{}, w);
    try w.writeAll(",\"input\":");
    try w.writeAll(a.input);
    try w.writeAll(",\"effects\":");
    try w.writeAll(a.effects);
    try w.writeAll(",\"requested_at\":");
    try std.json.Stringify.value(try rfc3339(arena, a.requested_ns), .{}, w);
    try w.writeAll(",\"expires_at\":");
    try std.json.Stringify.value(try rfc3339(arena, a.expires_ns), .{}, w);
    if (a.decided_ns != 0 and !App.isUnderWay(a)) {
        try w.writeAll(",\"decided_at\":");
        try std.json.Stringify.value(try rfc3339(arena, a.decided_ns), .{}, w);
    }
    if (a.reason) |r| {
        try w.writeAll(",\"reason\":");
        try std.json.Stringify.value(.{ .untrusted = r }, .{}, w);
    }
    try w.writeAll(",\"trace\":");
    try std.json.Stringify.value(a.trace, .{}, w);
    if (std.mem.eql(u8, status, "approved")) if (a.response) |res| {
        try w.writeAll(",\"response\":");
        try w.writeAll(res);
    };
    try w.writeAll("}");
    return aw.written();
}

pub fn problemResponse(arena: std.mem.Allocator, trace: []const u8, p: Problem) !Response {
    var aw: std.Io.Writer.Allocating = .init(arena);
    const w = &aw.writer;
    try w.writeAll("{\"ok\":false,\"trace\":");
    try std.json.Stringify.value(trace, .{}, w);
    try w.writeAll(",\"error\":");
    try std.json.Stringify.value(.{
        .type = p.type,
        .code = p.code,
        .title = p.title,
        .detail = p.detail,
        .path = p.path,
        .retryable = p.retryable,
        .next = p.next,
        .retry_after = p.retry_after,
    }, .{ .emit_null_optional_fields = false }, w);
    try w.writeAll("}");
    return .{ .status = p.status, .body = aw.written() };
}

/// Whether the Levenshtein distance between `a` and `b` is at most `max`.
fn editDistanceAtMost(a: []const u8, b: []const u8, comptime max: usize) bool {
    const n = 64;
    if (a.len >= n or b.len >= n) return false;
    if ((if (a.len > b.len) a.len - b.len else b.len - a.len) > max) return false;
    var prev: [n]usize = undefined;
    var cur: [n]usize = undefined;
    for (0..b.len + 1) |j| prev[j] = j;
    for (a, 0..) |ca, i| {
        cur[0] = i + 1;
        for (b, 0..) |cb, j| {
            const sub = prev[j] + @intFromBool(ca != cb);
            cur[j + 1] = @min(sub, prev[j + 1] + 1, cur[j] + 1);
        }
        @memcpy(prev[0 .. b.len + 1], cur[0 .. b.len + 1]);
    }
    return prev[b.len] <= max;
}

/// snake_case code for a Zig error name, used in problem+json `code`.
pub fn errorCode(comptime name: []const u8) []const u8 {
    comptime {
        var out: []const u8 = "";
        for (name, 0..) |c, i| {
            if (std.ascii.isUpper(c)) {
                if (i > 0) out = out ++ "_";
                out = out ++ [_]u8{std.ascii.toLower(c)};
            } else {
                out = out ++ [_]u8{c};
            }
        }
        return out;
    }
}

/// Human title for a Zig error name: `CustomerNotFound` -> `Customer not found`.
pub fn errorTitle(comptime name: []const u8) []const u8 {
    comptime {
        const code = errorCode(name);
        var out: [code.len]u8 = undefined;
        for (code, 0..) |c, i| out[i] = if (c == '_') ' ' else c;
        out[0] = std.ascii.toUpper(out[0]);
        const final = out;
        return &final;
    }
}

const testing = std.testing;

test "errorCode" {
    try testing.expectEqualStrings("customer_not_found", comptime errorCode("CustomerNotFound"));
    try testing.expectEqualStrings("plan_stale", comptime errorCode("PlanStale"));
}

test "errorTitle" {
    try testing.expectEqualStrings("Customer not found", comptime errorTitle("CustomerNotFound"));
}

test "parseMode" {
    try testing.expectEqual(Mode.live, parseMode("").?);
    try testing.expectEqual(Mode.plan, parseMode("mode=plan").?);
    try testing.expectEqual(Mode.plan, parseMode("fields=a&mode=plan").?);
    try testing.expectEqual(@as(?Mode, null), parseMode("mode=yolo"));
}

test "editDistanceAtMost" {
    try testing.expect(editDistanceAtMost("invoice.creat", "invoice.create", 1));
    try testing.expect(!editDistanceAtMost("customer.search", "invoice.create", 3));
}

const test_routes = struct {
    fn echo(c: *const Call) Outcome {
        const data = std.fmt.allocPrint(c.arena, "{{\"mode\":\"{s}\",\"body\":{s}}}", .{ @tagName(c.mode), c.body }) catch
            return .{ .err = Problem.framework(500, "internal", "oom") };
        return .{ .ok = .{ .data = data } };
    }
    fn fail(_: *const Call) Outcome {
        return .{ .err = .{
            .status = 422,
            .code = "customer_not_found",
            .type = "urn:op:test.fail:customer_not_found",
            .title = "Customer not found",
            .next = &.{.{ .op = "customer.search", .why = "find it" }},
        } };
    }
    fn clock(c: *const Call) Outcome {
        return .{ .ok = .{ .data = std.fmt.allocPrint(c.arena, "{{\"now_ns\":{d}}}", .{c.now_ns}) catch return .{ .err = Problem.framework(500, "internal", "oom") } } };
    }
    fn page(_: *const Call) Outcome {
        return .{ .ok = .{ .data = "{\"items\":[1,2]}", .next_cursor = "c2" } };
    }
    const all = [_]Route{
        .{ .name = "test.echo", .call = echo },
        .{ .name = "test.page", .call = page },
        .{ .name = "test.clock", .call = clock },
        .{ .name = "test.fail", .call = fail },
        .{ .name = "test.write", .call = echo, .idempotency_key_required = true },
    };
};

fn testHandle(arena: std.mem.Allocator, req: Request) !std.json.Value {
    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = testing.io, .routes = &test_routes.all, .store = &store };
    const res = app.handle(arena, req);
    var v = try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{});
    try v.object.put(arena, "_status", .{ .integer = res.status });
    return v;
}

test "App.handle wraps success in the envelope" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.echo", .query = "mode=plan", .body = "{\"a\":1}" });
    try testing.expectEqual(@as(i64, 200), v.object.get("_status").?.integer);
    try testing.expect(v.object.get("ok").?.bool);
    try testing.expect(!v.object.get("truncated").?.bool);
    try testing.expect(std.mem.startsWith(u8, v.object.get("trace").?.string, "tr_"));
    const data = v.object.get("data").?.object;
    try testing.expectEqualStrings("plan", data.get("mode").?.string);
    try testing.expectEqual(@as(i64, 1), data.get("body").?.object.get("a").?.integer);
}

test "App.handle: next_cursor goes in the envelope" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const v = try testHandle(arena_state.allocator(), .{ .method = .POST, .path = "/op/test.page" });
    try testing.expectEqualStrings("c2", v.object.get("next_cursor").?.string);
    try testing.expectEqual(@as(usize, 2), v.object.get("data").?.object.get("items").?.array.items.len);
}

test "App.handle: ?fields keeps the named members of data" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const v = try testHandle(arena_state.allocator(), .{
        .method = .POST,
        .path = "/op/test.echo",
        .query = "fields=mode%2Cbody.b.c,nope",
        .body = "{\"a\":1,\"b\":{\"c\":2,\"d\":3}}",
    });
    const data = v.object.get("data").?.object;
    try testing.expectEqual(@as(usize, 2), data.count());
    try testing.expectEqualStrings("live", data.get("mode").?.string);
    const body = data.get("body").?.object;
    try testing.expect(body.get("a") == null);
    try testing.expectEqual(@as(i64, 2), body.get("b").?.object.get("c").?.integer);
    try testing.expect(body.get("b").?.object.get("d") == null);
    try testing.expect(!v.object.get("truncated").?.bool);
}

test "App.handle: X-Agent-Budget trims data and says so" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena, "{\"lines\":[");
    for (0..40) |i| {
        if (i > 0) try body.append(arena, ',');
        try body.appendSlice(arena, "\"");
        try body.appendNTimes(arena, 'x', 500);
        try body.appendSlice(arena, "\"");
    }
    try body.appendSlice(arena, "]}");

    const full = try testHandle(arena, .{ .method = .POST, .path = "/op/test.echo", .body = body.items, .budget = 100_000 });
    try testing.expect(!full.object.get("truncated").?.bool);
    try testing.expectEqual(@as(usize, 40), full.object.get("data").?.object.get("body").?.object.get("lines").?.array.items.len);

    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = testing.io, .routes = &test_routes.all, .store = &store };
    const res = app.handle(arena, .{ .method = .POST, .path = "/op/test.echo", .body = body.items, .budget = 500 });
    try testing.expect(res.body.len <= 2000);
    const v = try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{});
    try testing.expect(v.object.get("ok").?.bool);
    try testing.expect(v.object.get("truncated").?.bool);
    try testing.expect(v.object.get("data").?.object.get("body").?.object.get("lines").?.array.items.len < 40);
}

test "replay reuses the call's clock" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sim: Sim = .init(0);
    sim.advance(5 * std.time.ns_per_s);
    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = sim.io(), .routes = &test_routes.all, .store = &store };
    const res = app.handle(arena, .{ .method = .POST, .path = "/op/test.clock", .body = "{}" });
    const env = try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{});
    const now = env.object.get("data").?.object.get("now_ns").?.integer;
    try testing.expect(now > 0);
    const id = env.object.get("trace").?.string;
    const rec = app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}/replay", .{id}) });
    try testing.expectEqual(@as(u16, 200), rec.status);

    // An hour later the clock differs; the replay still sees the recorded time.
    var later: Sim = .init(1);
    later.advance(std.time.ns_per_hour);
    const r = try replay(later.io(), &test_routes.all, arena, rec.body);
    try testing.expect(r.same);
}

test "App.handle renders problems" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.fail" });
    try testing.expectEqual(@as(i64, 422), v.object.get("_status").?.integer);
    try testing.expect(!v.object.get("ok").?.bool);
    const e = v.object.get("error").?.object;
    try testing.expectEqualStrings("customer_not_found", e.get("code").?.string);
    try testing.expectEqualStrings("customer.search", e.get("next").?.array.items[0].object.get("op").?.string);
    try testing.expect(e.get("path") == null);
}

test "App.handle: unknown op suggests close names" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.ecno" });
    try testing.expectEqual(@as(i64, 404), v.object.get("_status").?.integer);
    const e = v.object.get("error").?.object;
    try testing.expectEqualStrings("unknown_op", e.get("code").?.string);
    try testing.expect(e.get("next").?.array.items.len >= 1);
}

test "closeNames never suggests a live-channel command" {
    const call = struct {
        fn call(_: *const Call) Outcome {
            return .{ .ok = .{ .data = "{}" } };
        }
    }.call;
    const routes = [_]Route{
        .{ .name = "stream.subscribe", .call = call, .live = true },
        .{ .name = "stream.status", .call = call },
    };
    const app: App = .{ .io = testing.io, .routes = &routes, .store = undefined };
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const next = try app.closeNames(arena_state.allocator(), "stream.subscrib");
    try testing.expectEqual(@as(usize, 1), next.len);
    try testing.expectEqualStrings("stream.status", next[0].op);
}

test "App.handle: 428 without Idempotency-Key on a keyed op" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const v = try testHandle(arena, .{ .method = .POST, .path = "/op/test.write", .body = "{}" });
    try testing.expectEqual(@as(i64, 428), v.object.get("_status").?.integer);
    try testing.expectEqualStrings("idempotency_key_required", v.object.get("error").?.object.get("code").?.string);
    const empty = try testHandle(arena, .{ .method = .POST, .path = "/op/test.write", .body = "{}", .idempotency_key = "" });
    try testing.expectEqual(@as(i64, 428), empty.object.get("_status").?.integer);
    const ok = try testHandle(arena, .{ .method = .POST, .path = "/op/test.write", .body = "{}", .idempotency_key = "k" });
    try testing.expectEqual(@as(i64, 200), ok.object.get("_status").?.integer);
}

test "App.handle: wrong method, bad mode, other paths" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    try testing.expectEqual(@as(i64, 405), (try testHandle(arena, .{ .method = .GET, .path = "/op/test.echo" })).object.get("_status").?.integer);
    try testing.expectEqual(@as(i64, 400), (try testHandle(arena, .{ .method = .POST, .path = "/op/test.echo", .query = "mode=x" })).object.get("_status").?.integer);
    try testing.expectEqual(@as(i64, 404), (try testHandle(arena, .{ .method = .GET, .path = "/" })).object.get("_status").?.integer);
}

test {
    _ = Transport;
    _ = rest;
    _ = live_mod;
    _ = feed;
    _ = IoTransport;
    _ = sqlite;
    _ = store_mod;
    _ = @import("flush.zig");
    _ = mcp;
    _ = @import("sim.zig");
    _ = claims_mod;
    _ = migrate;
    _ = metrics;
}

test "group commit: calls at the same time share syncs, and no answer comes before its own" {
    const Ctx = struct {
        app: *const App,
        early: std.atomic.Value(u32) = .init(0),
        failed: std.atomic.Value(u32) = .init(0),
        fn work(c: *@This(), n: usize) void {
            for (0..20) |i| {
                var state: std.heap.ArenaAllocator = .init(testing.allocator);
                defer state.deinit();
                const a = state.allocator();
                const key = std.fmt.allocPrint(a, "k{d}-{d}", .{ n, i }) catch unreachable;
                const res = c.app.handle(a, .{ .method = .POST, .path = "/op/job.work", .body = "{}", .idempotency_key = key });
                if (res.status != 200) _ = c.failed.fetchAdd(1, .monotonic);
                // Its commit was one of those counted before the sync that let it go.
                const f = &c.app.store.flusher;
                f.mutex.lockUncancelable(c.app.io);
                defer f.mutex.unlock(c.app.io);
                if (f.synced < i + 1) _ = c.early.fetchAdd(1, .monotonic);
            }
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&buf, ".zig-cache/tmp/{s}/t.sqlite", .{tmp.sub_path}, 0);
    var store = try Store.open(path);
    defer store.close();
    try store.openFlusher(testing.io, testing.allocator);
    defer store.closeFlusher(testing.io);
    try testing.expect(store.flusher.log != null);
    const routes = [_]Route{.{ .name = "job.work", .idempotency_key_required = true, .call = job_routes.work }};
    const app: App = .{ .io = testing.io, .routes = &routes, .store = &store };
    var c: Ctx = .{ .app = &app };
    var threads: [8]std.Thread = undefined;
    for (&threads, 0..) |*t, n| t.* = try std.Thread.spawn(.{}, Ctx.work, .{ &c, n });
    for (threads) |t| t.join();
    try testing.expectEqual(@as(u32, 0), c.failed.load(.monotonic));
    try testing.expectEqual(@as(u32, 0), c.early.load(.monotonic));
    try testing.expectEqual(@as(usize, 160), try store.recordCount());
    try testing.expectEqual(@as(u64, 160), store.flusher.synced);
    try testing.expect(store.flusher.syncs.load(.monotonic) <= 160);
    try testing.expect(store.syncing); // the state others rely on

    // A sync that failed: writes answer 500 from then on, and the server is not healthy.
    testing.log_level = .err;
    store.flusher.failed.store(true, .release);
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const a = state.allocator();
    try testing.expectEqual(@as(u16, 500), app.handle(a, .{ .method = .POST, .path = "/op/job.work", .body = "{}", .idempotency_key = "after" }).status);
    try testing.expectEqual(@as(u16, 503), app.handle(a, .{ .method = .GET, .path = App.health_path }).status);
}

test "rfc3339" {
    var buf: [64]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    try testing.expectEqualStrings("2026-12-15T12:05:00Z", try rfc3339(fba.allocator(), 1_797_336_300 * std.time.ns_per_s));
}

const job_routes = struct {
    /// Records its input as a `things` record. Input "bad" is invalid; "boom" fails.
    fn work(c: *const Call) Outcome {
        if (std.mem.indexOf(u8, c.body, "bad") != null) {
            var p = Problem.framework(400, "invalid_input", "bad input");
            p.path = "/x";
            return .{ .err = p };
        }
        if (c.validate_only) return .{ .ok = .{ .data = "null" } };
        if (std.mem.indexOf(u8, c.body, "boom") != null)
            return .{ .err = .{ .status = 422, .code = "boom", .type = "urn:op:test.job:boom", .title = "Boom" } };
        const id = c.tx.newId("th") catch return .{ .err = Problem.framework(500, "internal", "store") };
        c.tx.insert("things", id, c.body) catch return .{ .err = Problem.framework(500, "internal", "store") };
        return .{ .ok = .{ .data = std.fmt.allocPrint(c.arena, "{{\"id\":\"{s}\"}}", .{id}) catch return .{ .err = Problem.framework(500, "internal", "oom") } } };
    }
    const all = [_]Route{
        .{ .name = "test.job", .call = work, .idempotency_key_required = true, .job = true },
        .{ .name = "test.free", .call = work, .job = true },
        .{ .name = "test.gated", .call = work, .idempotency_key_required = true, .job = true, .gated_effects = &.{.money} },
    };
};

const JobFixture = struct {
    store: Store,
    app: App = undefined,

    fn init(f: *JobFixture) !void {
        f.store = try Store.open(":memory:");
        f.app = .{ .io = testing.io, .routes = &job_routes.all, .store = &f.store };
    }

    fn call(f: *JobFixture, arena: std.mem.Allocator, req: Request) !struct { Response, std.json.ObjectMap } {
        const res = f.app.handle(arena, req);
        return .{ res, (try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{})).object };
    }

    fn get(f: *JobFixture, arena: std.mem.Allocator, url: []const u8) !std.json.ObjectMap {
        const res = f.app.handle(arena, .{ .method = .GET, .path = url });
        try testing.expectEqual(@as(u16, 200), res.status);
        return (try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{})).object;
    }
};

test "jobs: 202 job_started, same URL on retry, response once run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();

    const req: Request = .{ .method = .POST, .path = "/op/test.job", .body = "{\"n\":1}", .idempotency_key = "k1" };
    const res, const env = try f.call(arena, req);
    try testing.expectEqual(@as(u16, 202), res.status);
    try testing.expect(!env.get("ok").?.bool);
    try testing.expectEqualStrings("job_started", env.get("error").?.object.get("code").?.string);
    try testing.expect(!env.get("error").?.object.get("retryable").?.bool);
    const url = env.get("job").?.string;
    try testing.expect(std.mem.startsWith(u8, url, "/_agent/jobs/job_"));
    try testing.expectEqual(@as(usize, 0), try f.store.recordCount());

    const queued = try f.get(arena, url);
    try testing.expectEqualStrings("queued", queued.get("status").?.string);
    try testing.expect(queued.get("response") == null);
    try testing.expectEqualStrings(env.get("trace").?.string, queued.get("trace").?.string);

    const again, const again_env = try f.call(arena, req);
    try testing.expectEqual(@as(u16, 202), again.status);
    try testing.expect(again.replayed);
    try testing.expectEqualStrings(url, again_env.get("job").?.string);
    const other, _ = try f.call(arena, .{ .method = .POST, .path = "/op/test.job", .body = "{\"n\":2}", .idempotency_key = "k1" });
    try testing.expectEqual(@as(u16, 422), other.status);

    try testing.expectEqual(@as(usize, 1), try f.app.runJobs(testing.allocator));
    try testing.expectEqual(@as(usize, 0), try f.app.runJobs(testing.allocator));
    try testing.expectEqual(@as(usize, 1), try f.store.recordCount());

    const done = try f.get(arena, url);
    try testing.expectEqualStrings("succeeded", done.get("status").?.string);
    const response = done.get("response").?.object;
    try testing.expect(response.get("ok").?.bool);
    try testing.expectEqualStrings(done.get("trace").?.string, response.get("trace").?.string);
    const run_trace = try f.get(arena, try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{done.get("trace").?.string}));
    try testing.expectEqualStrings("ok", run_trace.get("decision").?.object.get("outcome").?.string);
    try testing.expectEqual(@as(usize, 1), run_trace.get("effects").?.array.items.len);
    const start_trace = try f.get(arena, try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{env.get("trace").?.string}));
    try testing.expectEqualStrings("job_started", start_trace.get("decision").?.object.get("outcome").?.string);

    const final, const final_env = try f.call(arena, req);
    try testing.expectEqual(@as(u16, 200), final.status);
    try testing.expect(final.replayed);
    try testing.expectEqualStrings(response.get("data").?.object.get("id").?.string, final_env.get("data").?.object.get("id").?.string);
}

test "jobs: input errors are synchronous; plan mode runs at once; a failed run" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();

    const bad, const bad_env = try f.call(arena, .{ .method = .POST, .path = "/op/test.job", .body = "\"bad\"", .idempotency_key = "k" });
    try testing.expectEqual(@as(u16, 400), bad.status);
    try testing.expectEqualStrings("/x", bad_env.get("error").?.object.get("path").?.string);
    const missing, _ = try f.call(arena, .{ .method = .POST, .path = "/op/test.job", .body = "{}" });
    try testing.expectEqual(@as(u16, 428), missing.status);

    const plan, const plan_env = try f.call(arena, .{ .method = .POST, .path = "/op/test.job", .query = "mode=plan", .body = "{}", .idempotency_key = "p" });
    try testing.expectEqual(@as(u16, 200), plan.status);
    try testing.expect(plan_env.get("plan") != null);
    try testing.expectEqual(@as(usize, 0), (try f.app.jobs(arena, false)).len);

    // Without a key each call is a new job.
    _, const a = try f.call(arena, .{ .method = .POST, .path = "/op/test.free", .body = "\"boom\"" });
    _, const b = try f.call(arena, .{ .method = .POST, .path = "/op/test.free", .body = "\"boom\"" });
    try testing.expect(!std.mem.eql(u8, a.get("job").?.string, b.get("job").?.string));
    try testing.expectEqual(@as(usize, 2), (try f.app.jobs(arena, true)).len);
    try testing.expectEqual(@as(usize, 2), try f.app.runJobs(testing.allocator));
    const failed = try f.get(arena, a.get("job").?.string);
    try testing.expectEqualStrings("failed", failed.get("status").?.string);
    const response = failed.get("response").?.object;
    try testing.expect(!response.get("ok").?.bool);
    try testing.expectEqualStrings("boom", response.get("error").?.object.get("code").?.string);
    try testing.expectEqual(@as(usize, 0), (try f.app.jobs(arena, true)).len);

    const missing_job = f.app.handle(arena, .{ .method = .GET, .path = "/_agent/jobs/job_nope" });
    try testing.expectEqual(@as(u16, 404), missing_job.status);
}

test "jobs: a commit of a job op queues the plan's writes" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();

    _, const plan = try f.call(arena, .{ .method = .POST, .path = "/op/test.job", .query = "mode=plan", .body = "{\"n\":3}", .idempotency_key = "c" });
    const token = plan.get("plan").?.object.get("commit_token").?.string;
    const commit: Request = .{ .method = .POST, .path = "/op/test.job/commit", .body = try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{token}), .idempotency_key = "c" };
    const res, const env = try f.call(arena, commit);
    try testing.expectEqual(@as(u16, 202), res.status);
    const url = env.get("job").?.string;
    _, const again = try f.call(arena, commit);
    try testing.expectEqualStrings(url, again.get("job").?.string);
    try testing.expectEqual(@as(usize, 0), try f.store.recordCount());

    try testing.expectEqual(@as(usize, 1), try f.app.runJobs(testing.allocator));
    try testing.expectEqual(@as(usize, 1), try f.store.recordCount());
    const done = try f.get(arena, url);
    try testing.expectEqualStrings("succeeded", done.get("status").?.string);
    try testing.expectEqualStrings(plan.get("data").?.object.get("id").?.string, done.get("response").?.object.get("data").?.object.get("id").?.string);
    const after, _ = try f.call(arena, commit);
    try testing.expectEqual(@as(u16, 200), after.status);
}

/// A job op that calls out, then writes. `stop_after_call` answers an error once the
/// service has answered, so nothing after the call is committed: what a process stopped
/// there leaves, once the job's row is put back to `running` (`leaveRunning`).
const resume_test = struct {
    var stop_after_call = false;

    fn work(c: *const Call) Outcome {
        if (c.validate_only) return .{ .ok = .{ .data = "null" } };
        const failed: Outcome = .{ .err = Problem.framework(500, "internal", "stopped") };
        const response = c.tx.external("svc.echo", c.body, "{\"planned\":true}") catch return failed;
        if (stop_after_call and c.mode == .live) return failed;
        const id = c.tx.newId("th") catch return failed;
        c.tx.insert("things", id, c.body) catch return failed;
        return .{ .ok = .{ .data = response } };
    }
    const routes = [_]Route{.{ .name = "test.send", .call = work, .idempotency_key_required = true, .job = true }};

    fn leaveRunning(store: *Store) !void {
        try store.db.exec("UPDATE jobs SET status = 'running', response = NULL, response_status = 0");
    }

    /// Plan `op` with key "r" and commit it; the commit request, whose job is queued.
    fn commit(app: *const App, arena: std.mem.Allocator, comptime op: []const u8) !Request {
        const planned = app.handle(arena, .{ .method = .POST, .path = "/op/" ++ op, .query = "mode=plan", .body = "{\"n\":1}", .idempotency_key = "r" });
        const plan = (try std.json.parseFromSliceLeaky(std.json.Value, arena, planned.body, .{})).object.get("plan").?.object;
        const req: Request = .{
            .method = .POST,
            .path = "/op/" ++ op ++ "/commit",
            .body = try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{plan.get("commit_token").?.string}),
            .idempotency_key = "r",
        };
        try testing.expectEqual(@as(u16, 202), app.handle(arena, req).status);
        return req;
    }
};

test "jobs: a committed plan stopped after its outside call runs again with the same key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var svc: ext_test.Service = .{};
    const app: App = .{ .io = testing.io, .routes = &resume_test.routes, .store = &store, .externals = svc.externals() };
    const commit = try resume_test.commit(&app, arena, "test.send");

    resume_test.stop_after_call = true;
    defer resume_test.stop_after_call = false;
    _ = try app.runJobs(testing.allocator);
    try testing.expectEqual(@as(usize, 1), svc.calls);
    try testing.expectEqual(@as(usize, 0), try store.recordCount());
    const first_key = try arena.dupe(u8, svc.last_key[0..svc.last_key_len]);
    try resume_test.leaveRunning(&store);

    resume_test.stop_after_call = false;
    _ = try app.runJobs(testing.allocator);
    try testing.expectEqual(@as(usize, 2), svc.calls);
    try testing.expectEqualStrings(first_key, svc.last_key[0..svc.last_key_len]);
    try testing.expectEqual(@as(usize, 1), try store.recordCount());
    try testing.expectEqual(@as(u16, 200), app.handle(arena, commit).status);

    // Stopped after its commit instead: the stored response, and no further call.
    try resume_test.leaveRunning(&store);
    _ = try app.runJobs(testing.allocator);
    try testing.expectEqual(@as(usize, 2), svc.calls);
    try testing.expectEqual(@as(usize, 1), try store.recordCount());
    try testing.expectEqual(@as(u16, 200), app.handle(arena, commit).status);
}

test "jobs: a committed plan stopped after its writes were applied succeeds without writing again" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();
    const commit = try resume_test.commit(&f.app, arena, "test.job");

    _ = try f.app.runJobs(testing.allocator);
    const before, const first = try f.call(arena, commit);
    try testing.expectEqual(@as(u16, 200), before.status);
    try resume_test.leaveRunning(&f.store);

    _ = try f.app.runJobs(testing.allocator);
    const after, const second = try f.call(arena, commit);
    try testing.expectEqual(@as(u16, 200), after.status);
    try testing.expectEqualStrings(first.get("data").?.object.get("id").?.string, second.get("data").?.object.get("id").?.string);
    try testing.expectEqual(@as(usize, 1), try f.store.recordCount());
}

test "jobs: cancel a queued job; a retry starts a new one" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();

    const req: Request = .{ .method = .POST, .path = "/op/test.job", .body = "{}", .idempotency_key = "x" };
    _, const env = try f.call(arena, req);
    const url = env.get("job").?.string;
    const id = url["/_agent/jobs/".len..];
    _ = try f.app.cancelJob(arena, id);
    try testing.expectError(error.JobNotQueued, f.app.cancelJob(arena, id));
    try testing.expectError(error.JobNotFound, f.app.cancelJob(arena, "job_nope"));
    try testing.expectEqual(@as(usize, 0), try f.app.runJobs(testing.allocator));
    try testing.expectEqualStrings("cancelled", (try f.get(arena, url)).get("status").?.string);
    _, const again = try f.call(arena, req);
    try testing.expect(!std.mem.eql(u8, url, again.get("job").?.string));
}

test "jobs: event stream ends with the terminal status" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();

    _, const env = try f.call(arena, .{ .method = .POST, .path = "/op/test.job", .body = "{}", .idempotency_key = "s" });
    const url = env.get("job").?.string;
    const sse = f.app.handle(arena, .{ .method = .GET, .path = url, .event_stream = true });
    try testing.expectEqualStrings("text/event-stream", sse.content_type);
    try testing.expectEqualStrings(url["/_agent/jobs/".len..], sse.job_stream.?);
    _ = try f.app.runJobs(testing.allocator);

    const Sink = struct {
        out: *std.ArrayList(u8),
        gpa: std.mem.Allocator,
        pub fn send(s: @This(), bytes: []const u8) !void {
            try s.out.appendSlice(s.gpa, bytes);
        }
    };
    var out: std.ArrayList(u8) = .empty;
    try f.app.streamJob(testing.allocator, sse.job_stream.?, Sink{ .out = &out, .gpa = arena });
    try testing.expect(std.mem.startsWith(u8, out.items, "event: succeeded\ndata: {\"id\":\"job_"));
    try testing.expect(std.mem.endsWith(u8, out.items, "}\n\n"));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, out.items, "event: "));
}

test "jobs: a gated job op starts its job once approved" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();

    const req: Request = .{ .method = .POST, .path = "/op/test.gated", .body = "{}", .idempotency_key = "g" };
    const res, const env = try f.call(arena, req);
    try testing.expectEqual(@as(u16, 202), res.status);
    try testing.expectEqualStrings("approval_required", env.get("error").?.object.get("code").?.string);
    const ap_id = env.get("approval").?.string["/_agent/approvals/".len..];
    const doc = try std.json.parseFromSliceLeaky(std.json.Value, arena, try f.app.decide(arena, ap_id, true, null), .{});
    const started = doc.object.get("response").?.object;
    try testing.expectEqualStrings("job_started", started.get("error").?.object.get("code").?.string);
    const url = started.get("job").?.string;
    _, const retry = try f.call(arena, req);
    try testing.expectEqualStrings(url, retry.get("job").?.string);
    try testing.expectEqual(@as(usize, 1), try f.app.runJobs(testing.allocator));
    const done, _ = try f.call(arena, req);
    try testing.expectEqual(@as(u16, 200), done.status);
}

/// The progress test's view of its own job, taken from inside the handler mid-run.
const progress_probe = struct {
    var app: ?*const App = null;
    var job_id: []const u8 = "";
    var seen: [512]u8 = undefined;
    var seen_len: usize = 0;
    var events: [2048]u8 = undefined;
    var events_len: usize = 0;

    fn call(c: *const Call) Outcome {
        if (c.validate_only) return .{ .ok = .{ .data = "null" } };
        c.tx.progress(.{ .done = 1, .total = 4, .message = "first of four" });
        c.tx.progress(.{ .done = 2, .total = 4, .message = "halfway" });
        // What a GET of the job answers right now, while this run holds the store lock.
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        if (app) |a| if (a.job(fba.allocator(), job_id) catch null) |doc| {
            @memcpy(seen[0..doc.len], doc);
            seen_len = doc.len;
        };
        return .{ .ok = .{ .data = "{\"counted\":4}" } };
    }
};

test "jobs: progress is visible while the job runs, and gone once it ends" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const routes = [_]Route{.{ .name = "test.slow", .call = progress_probe.call, .idempotency_key_required = true, .job = true }};
    const app: App = .{ .io = testing.io, .routes = &routes, .store = &store };
    progress_probe.app = &app;

    const started = app.handle(arena, .{ .method = .POST, .path = "/op/test.slow", .body = "{}", .idempotency_key = "p" });
    try testing.expectEqual(@as(u16, 202), started.status);
    const env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, started.body, .{})).object;
    const url = env.get("job").?.string;
    progress_probe.job_id = url["/_agent/jobs/".len..];

    try testing.expectEqual(@as(usize, 1), try app.runJobs(testing.allocator));
    const mid = (try std.json.parseFromSliceLeaky(std.json.Value, arena, progress_probe.seen[0..progress_probe.seen_len], .{})).object;
    try testing.expectEqualStrings("running", mid.get("status").?.string);
    const p = mid.get("progress").?.object;
    try testing.expectEqual(@as(i64, 2), p.get("done").?.integer);
    try testing.expectEqual(@as(i64, 4), p.get("total").?.integer);
    try testing.expectEqualStrings("halfway", p.get("message").?.string);

    // Once it ended the store answers, without progress.
    const done = (try std.json.parseFromSliceLeaky(std.json.Value, arena, (try app.job(arena, progress_probe.job_id)).?, .{})).object;
    try testing.expectEqualStrings("succeeded", done.get("status").?.string);
    try testing.expect(done.get("progress") == null);

    // Outside a job run, progress reports go nowhere.
    var tx: Tx = .{ .store = &store, .arena = arena, .mode = .live, .op = "x", .id_seed = "s", .io = testing.io };
    tx.progress(.{ .done = 1 });
}

test "Running: start, report, snapshot, finish; long messages are cut" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var r: store_mod.Running = .{};
    const j: store_mod.Job = .{ .id = "job_1", .op = "a.b", .idem_key = "", .input = "{}", .input_hash = "", .status = "running", .created_ns = 1, .updated_ns = 2, .trace = "tr_1" };
    try testing.expect((try r.snapshot(testing.io, arena, "job_1")) == null);
    r.start(testing.io, j);
    const plain = (try r.snapshot(testing.io, arena, "job_1")).?;
    try testing.expect(plain.progress == null);
    try testing.expectEqualStrings("a.b", plain.op);
    r.report(testing.io, "job_1", 9, .{ .done = 3, .message = &@as([300]u8, @splat('x')) });
    const reported = (try r.snapshot(testing.io, arena, "job_1")).?;
    try testing.expectEqual(@as(i64, 9), reported.updated_ns);
    try testing.expectEqual(@as(u64, 3), reported.progress.?.done);
    try testing.expect(reported.progress.?.total == null);
    try testing.expectEqual(@as(usize, 256), reported.progress.?.message.len);
    r.report(testing.io, "job_2", 9, .{ .done = 1 });
    r.finish(testing.io, "job_1");
    try testing.expect((try r.snapshot(testing.io, arena, "job_1")) == null);
}

test "auto_approve runs gated ops at once, except those in auto_approve_except" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var f: JobFixture = .{ .store = undefined };
    try f.init();
    defer f.store.close();

    f.app.auto_approve = true;
    const req: Request = .{ .method = .POST, .path = "/op/test.gated", .body = "{}", .idempotency_key = "a" };
    const res, const env = try f.call(arena, req);
    try testing.expectEqual(@as(u16, 202), res.status);
    try testing.expectEqualStrings("job_started", env.get("error").?.object.get("code").?.string);

    f.app.auto_approve_except = &.{"test.gated"};
    var held = req;
    held.idempotency_key = "b";
    const res2, const env2 = try f.call(arena, held);
    try testing.expectEqual(@as(u16, 202), res2.status);
    try testing.expectEqualStrings("approval_required", env2.get("error").?.object.get("code").?.string);
}

const budget_routes = [_]Route{
    .{ .name = "test.priced", .call = test_routes.echo, .cost = 2 },
    .{ .name = "test.priced_write", .call = test_routes.echo, .cost = 2, .idempotency_key_required = true },
    .{ .name = "test.free", .call = test_routes.echo },
};

fn budgetCall(app: *const App, arena: std.mem.Allocator, req: Request) !struct { Response, std.json.ObjectMap } {
    const res = app.handle(arena, req);
    return .{ res, (try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{})).object };
}

fn costOf(env: std.json.ObjectMap) ![2]?i64 {
    const c = (env.get("cost") orelse return error.NoCost).object;
    return .{ c.get("units").?.integer, if (c.get("remaining")) |r| r.integer else null };
}

/// Headers for tests: a list of lowercase name/value pairs.
const TestHeaders = struct {
    pairs: []const [2][]const u8,
    fn get(ctx: *const anyopaque, name: []const u8) ?[]const u8 {
        const h: *const TestHeaders = @ptrCast(@alignCast(ctx));
        for (h.pairs) |p| if (std.mem.eql(u8, p[0], name)) return p[1];
        return null;
    }
    fn headers(h: *const TestHeaders) Headers {
        return .{ .ctx = h, .get = get };
    }
};

test "callers: peer, header, credential and forwardedFor" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const none: TestHeaders = .{ .pairs = &.{} };
    const bare: CallerSource = .{ .arena = arena, .peer = "10.0.0.1", .headers = none.headers() };

    try testing.expectEqualStrings("ip:10.0.0.1", callers.peer(bare).?);
    try testing.expect(callers.peer(.{ .arena = arena, .peer = null }) == null);

    const by_id = callers.header("x-agent-id");
    const with_id: TestHeaders = .{ .pairs = &.{.{ "x-agent-id", " agent-7 " }} };
    try testing.expectEqualStrings("id:agent-7", by_id(.{ .arena = arena, .peer = "10.0.0.1", .headers = with_id.headers() }).?);
    try testing.expectEqualStrings("ip:10.0.0.1", by_id(bare).?);

    const tok_a: TestHeaders = .{ .pairs = &.{.{ "authorization", "Bearer a" }} };
    const tok_b: TestHeaders = .{ .pairs = &.{.{ "authorization", "Bearer b" }} };
    const ca = callers.credential(.{ .arena = arena, .peer = "10.0.0.1", .headers = tok_a.headers() }).?;
    const cb = callers.credential(.{ .arena = arena, .peer = "10.0.0.1", .headers = tok_b.headers() }).?;
    try testing.expect(std.mem.startsWith(u8, ca, "cred:") and ca.len == "cred:".len + 16);
    try testing.expect(!std.mem.eql(u8, ca, cb));
    try testing.expect(std.mem.indexOf(u8, ca, "Bearer") == null);
    try testing.expectEqualStrings(ca, callers.credential(.{ .arena = arena, .peer = "10.9.9.9", .headers = tok_a.headers() }).?);
    try testing.expectEqualStrings("ip:10.0.0.1", callers.credential(bare).?);

    const xff = callers.forwardedFor(&.{ "10.0.0.1", "10.0.0.2" });
    const chain: TestHeaders = .{ .pairs = &.{.{ "x-forwarded-for", "6.6.6.6, 203.0.113.9, 10.0.0.2" }} };
    // From a trusted proxy: the rightmost untrusted address, not the spoofable leftmost.
    try testing.expectEqualStrings("ip:203.0.113.9", xff(.{ .arena = arena, .peer = "10.0.0.1", .headers = chain.headers() }).?);
    // From anyone else the header is ignored.
    try testing.expectEqualStrings("ip:198.51.100.4", xff(.{ .arena = arena, .peer = "198.51.100.4", .headers = chain.headers() }).?);
    // A trusted proxy without the header, or with only trusted entries.
    try testing.expectEqualStrings("ip:10.0.0.1", xff(bare).?);
    const only: TestHeaders = .{ .pairs = &.{.{ "x-forwarded-for", "10.0.0.2" }} };
    try testing.expectEqualStrings("ip:10.0.0.2", xff(.{ .arena = arena, .peer = "10.0.0.1", .headers = only.headers() }).?);
}

test "budgets: App.caller_of decides whose budget a call spends, for /op and /mcp" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var sim: Sim = .init(1);
    const app: App = .{
        .io = sim.io(),
        .routes = &budget_routes,
        .store = &store,
        .cost_budget = .{ .units = 4 },
        .caller_of = callers.header("x-agent-id"),
    };
    const agent_a: TestHeaders = .{ .pairs = &.{.{ "x-agent-id", "a" }} };
    const agent_b: TestHeaders = .{ .pairs = &.{.{ "x-agent-id", "b" }} };
    // Same address, different agents: separate budgets.
    const req_a: Request = .{ .method = .POST, .path = "/op/test.priced", .body = "{}", .caller = "10.0.0.1", .headers = agent_a.headers() };
    const req_b: Request = .{ .method = .POST, .path = "/op/test.priced", .body = "{}", .caller = "10.0.0.1", .headers = agent_b.headers() };
    _, const a1 = try budgetCall(&app, arena, req_a);
    try testing.expectEqual([2]?i64{ 2, 2 }, try costOf(a1));
    _, const b1 = try budgetCall(&app, arena, req_b);
    try testing.expectEqual([2]?i64{ 2, 2 }, try costOf(b1));
    _, const a2 = try budgetCall(&app, arena, req_a);
    try testing.expectEqual([2]?i64{ 2, 0 }, try costOf(a2));
    const refused, _ = try budgetCall(&app, arena, req_a);
    try testing.expectEqual(@as(u16, 429), refused.status);

    // MCP tools/call spends from the same budget as /op.
    const call_body =
        \\{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"test_priced","arguments":{}}}
    ;
    const called = app.handle(arena, .{ .method = .POST, .path = "/mcp", .headers = agent_b.headers(), .caller = "10.0.0.1", .body = call_body });
    try testing.expect(std.mem.indexOf(u8, called.body, "\"isError\":false") != null);
    const b_after, _ = try budgetCall(&app, arena, req_b);
    try testing.expectEqual(@as(u16, 429), b_after.status);
}

test "MCP 2026-07-28: no handshake, checked headers, and the old era beside it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var sim: Sim = .init(1);
    const app: App = .{ .io = sim.io(), .routes = &budget_routes, .store = &store };
    const T = struct {
        fn send(a: *const App, ar: std.mem.Allocator, hs: []const [2][]const u8, method: []const u8, params: []const u8) !struct { Response, std.json.Value } {
            const with: TestHeaders = .{ .pairs = hs };
            const body = try std.fmt.allocPrint(ar, "{{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"{s}\",\"params\":{s}}}", .{ method, params });
            const res = a.handle(ar, .{ .method = .POST, .path = "/mcp", .headers = with.headers(), .body = body });
            return .{ res, try std.json.parseFromSliceLeaky(std.json.Value, ar, res.body, .{}) };
        }
        fn code(v: std.json.Value) i64 {
            return v.object.get("error").?.object.get("code").?.integer;
        }
    };
    const meta = "\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\",\"io.modelcontextprotocol/clientCapabilities\":{}}";
    const v: [2][]const u8 = .{ "mcp-protocol-version", "2026-07-28" };

    const found, const f = try T.send(&app, arena, &.{ v, .{ "mcp-method", "server/discover" } }, "server/discover", "{" ++ meta ++ "}");
    try testing.expectEqual(@as(u16, 200), found.status);
    const result = f.object.get("result").?.object;
    try testing.expectEqualStrings("2026-07-28", result.get("supportedVersions").?.array.items[0].string);
    try testing.expectEqualStrings("complete", result.get("resultType").?.string);
    try testing.expectEqualStrings("public", result.get("cacheScope").?.string);
    try testing.expect(result.get("_meta").?.object.get("io.modelcontextprotocol/serverInfo") != null);
    try testing.expect(found.mcp_session == null);

    const call = "{\"name\":\"test_priced\",\"arguments\":{}," ++ meta ++ "}";
    const called, const c = try T.send(&app, arena, &.{ v, .{ "mcp-method", "tools/call" }, .{ "mcp-name", "test_priced" } }, "tools/call", call);
    try testing.expectEqual(@as(u16, 200), called.status);
    try testing.expect(!c.object.get("result").?.object.get("isError").?.bool);
    try testing.expectEqualStrings("complete", c.object.get("result").?.object.get("resultType").?.string);
    // The trace stays beside the server's name.
    try testing.expect(c.object.get("result").?.object.get("_meta").?.object.get("trace") != null);

    // Headers that are missing or name something else than the body.
    for ([_][]const [2][]const u8{
        &.{ .{ "mcp-method", "tools/call" }, .{ "mcp-name", "test_priced" } },
        &.{ .{ "mcp-protocol-version", "2025-11-25" }, .{ "mcp-method", "tools/call" }, .{ "mcp-name", "test_priced" } },
        &.{ v, .{ "mcp-name", "test_priced" } },
        &.{ v, .{ "mcp-method", "tools/list" }, .{ "mcp-name", "test_priced" } },
        &.{ v, .{ "mcp-method", "tools/call" } },
        &.{ v, .{ "mcp-method", "tools/call" }, .{ "mcp-name", "test_other" } },
    }) |hs| {
        const res, const e = try T.send(&app, arena, hs, "tools/call", call);
        try testing.expectEqual(@as(u16, 400), res.status);
        try testing.expectEqual(@as(i64, -32020), T.code(e));
    }

    // Another version, in the body or only in the header.
    const future = "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2099-01-01\",\"io.modelcontextprotocol/clientCapabilities\":{}}}";
    for ([_][]const u8{ future, "{}" }) |params| {
        const res, const e = try T.send(&app, arena, &.{ .{ "mcp-protocol-version", "2099-01-01" }, .{ "mcp-method", "tools/list" } }, "tools/list", params);
        try testing.expectEqual(@as(u16, 400), res.status);
        try testing.expectEqual(@as(i64, -32022), T.code(e));
        try testing.expectEqualStrings("2099-01-01", e.object.get("error").?.object.get("data").?.object.get("requested").?.string);
    }

    // No capabilities, and methods that ended with the handshake.
    const bare, const b = try T.send(&app, arena, &.{ v, .{ "mcp-method", "tools/list" } }, "tools/list", "{\"_meta\":{\"io.modelcontextprotocol/protocolVersion\":\"2026-07-28\"}}");
    try testing.expectEqual(@as(u16, 400), bare.status);
    try testing.expectEqual(@as(i64, -32602), T.code(b));
    const ping, const p = try T.send(&app, arena, &.{ v, .{ "mcp-method", "ping" } }, "ping", "{" ++ meta ++ "}");
    try testing.expectEqual(@as(u16, 404), ping.status);
    try testing.expectEqual(@as(i64, -32601), T.code(p));

    // The old era: a handshake, then requests that name the version in the header alone.
    const opened, const o = try T.send(&app, arena, &.{}, "initialize", "{\"protocolVersion\":\"2025-11-25\"}");
    try testing.expect(opened.mcp_session != null);
    try testing.expectEqualStrings("2025-11-25", o.object.get("result").?.object.get("protocolVersion").?.string);
    const listed, const l = try T.send(&app, arena, &.{.{ "mcp-protocol-version", "2025-11-25" }}, "tools/list", "{}");
    try testing.expectEqual(@as(u16, 200), listed.status);
    try testing.expect(l.object.get("result").?.object.get("resultType") == null);
}

test "budgets: cost in the envelope, 429 budget_exceeded, per caller, per window" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var sim: Sim = .init(1);

    // Without a budget the units are reported, nothing is counted.
    const free_app: App = .{ .io = sim.io(), .routes = &budget_routes, .store = &store };
    _, const unlimited = try budgetCall(&free_app, arena, .{ .method = .POST, .path = "/op/test.priced", .body = "{}" });
    try testing.expectEqual([2]?i64{ 2, null }, try costOf(unlimited));

    const app: App = .{ .io = sim.io(), .routes = &budget_routes, .store = &store, .cost_budget = .{ .units = 5, .window_ns = std.time.ns_per_hour } };
    const a: Request = .{ .method = .POST, .path = "/op/test.priced", .body = "{}", .caller = "10.0.0.1" };
    _, const first = try budgetCall(&app, arena, a);
    try testing.expectEqual([2]?i64{ 2, 3 }, try costOf(first));
    _, const second = try budgetCall(&app, arena, a);
    try testing.expectEqual([2]?i64{ 2, 1 }, try costOf(second));

    sim.advance(10 * std.time.ns_per_min);
    const refused, const over = try budgetCall(&app, arena, a);
    try testing.expectEqual(@as(u16, 429), refused.status);
    const err = over.get("error").?.object;
    try testing.expectEqualStrings("budget_exceeded", err.get("code").?.string);
    try testing.expect(err.get("retryable").?.bool);
    try testing.expectEqual(@as(i64, 50 * 60), err.get("retry_after").?.integer);
    try testing.expectEqual([2]?i64{ 0, 1 }, try costOf(over));
    const trace = (try std.json.parseFromSliceLeaky(std.json.Value, arena, app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{over.get("trace").?.string}) }).body, .{})).object;
    try testing.expectEqualStrings("budget_exceeded", trace.get("decision").?.object.get("code").?.string);

    // Ops without a cost are never refused nor priced; other callers have their own budget.
    const free_res, const free = try budgetCall(&app, arena, .{ .method = .POST, .path = "/op/test.free", .body = "{}", .caller = "10.0.0.1" });
    try testing.expectEqual(@as(u16, 200), free_res.status);
    try testing.expect(free.get("cost") == null);
    _, const other = try budgetCall(&app, arena, .{ .method = .POST, .path = "/op/test.priced", .body = "{}", .caller = "10.0.0.2" });
    try testing.expectEqual([2]?i64{ 2, 3 }, try costOf(other));

    // A new window starts once the old one ends.
    sim.advance(51 * std.time.ns_per_min);
    _, const renewed = try budgetCall(&app, arena, a);
    try testing.expectEqual([2]?i64{ 2, 3 }, try costOf(renewed));

    // Replays are free; plans and commits are charged.
    const w: Request = .{ .method = .POST, .path = "/op/test.priced_write", .body = "{}", .idempotency_key = "k", .caller = "10.0.0.3" };
    _, const live_res = try budgetCall(&app, arena, w);
    try testing.expectEqual([2]?i64{ 2, 3 }, try costOf(live_res));
    const again, const replayed = try budgetCall(&app, arena, w);
    try testing.expect(again.replayed);
    try testing.expectEqual([2]?i64{ 0, 3 }, try costOf(replayed));
    var p = w;
    p.query = "mode=plan";
    p.idempotency_key = "k2";
    _, const plan = try budgetCall(&app, arena, p);
    try testing.expectEqual([2]?i64{ 2, 1 }, try costOf(plan));
    const commit, const committed = try budgetCall(&app, arena, .{
        .method = .POST,
        .path = "/op/test.priced_write/commit",
        .body = try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{plan.get("plan").?.object.get("commit_token").?.string}),
        .idempotency_key = "k2",
        .caller = "10.0.0.3",
    });
    try testing.expectEqual(@as(u16, 429), commit.status);
    try testing.expectEqualStrings("budget_exceeded", committed.get("error").?.object.get("code").?.string);
}

const ext_test = struct {
    /// Calls `svc.echo` with its body and stores the response as a `calls` record.
    fn handler(c: *const Call) Outcome {
        const response = c.tx.external("svc.echo", c.body, "{\"planned\":true}") catch |err| return .{ .err = switch (err) {
            error.ExternalFailed => blk: {
                var p = Problem.framework(500, "internal", "External call failed");
                p.retryable = true;
                break :blk p;
            },
            else => Problem.framework(500, "internal", "store"),
        } };
        const id = c.tx.newId("call") catch return .{ .err = Problem.framework(500, "internal", "store") };
        c.tx.insert("calls", id, response) catch return .{ .err = Problem.framework(500, "internal", "store") };
        return .{ .ok = .{ .data = response } };
    }
    const routes = [_]Route{.{ .name = "test.ext", .call = handler, .idempotency_key_required = true }};

    const Service = struct {
        calls: usize = 0,
        last_key: [64]u8 = undefined,
        last_key_len: usize = 0,
        fail: bool = false,

        fn call(ctx: ?*const anyopaque, req: ExternalRequest) anyerror![]const u8 {
            const s: *Service = @ptrCast(@alignCast(@constCast(ctx.?)));
            s.calls += 1;
            @memcpy(s.last_key[0..req.key.len], req.key);
            s.last_key_len = req.key.len;
            if (s.fail) return error.ServiceDown;
            return std.fmt.allocPrint(req.arena, "{{\"service\":\"{s}\",\"echo\":{s}}}", .{ req.service, req.request });
        }

        fn externals(s: *Service) Externals {
            return .{ .ctx = s, .call = call };
        }
    };
};

test "a body names a reserved member however it is written, and only a whole one gets the host's" {
    try testing.expect(App.mayReserve("{\"_caller\":1}"));
    try testing.expect(App.mayReserve("{\"a\":{},\"_request\":1}"));
    try testing.expect(App.mayReserve("{\"\\u005fcaller\":1}"));
    try testing.expect(App.mayReserve("{\"_c\\u0061ller\":1}"));
    try testing.expect(!App.mayReserve("{\"a_b\":\"_c\\\\\"}"));

    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const routes = [_]Route{};
    const app: App = .{ .io = testing.io, .routes = &routes, .store = &store };
    var r = ext_test.routes[0];
    r.auth = .required;
    r.context = .{ .request = true };
    const req: Request = .{ .method = .POST, .path = "/", .subject = "ana" };
    for ([_][]const u8{ "{}", " {\"a\": 1 } ", "{\"a\":\"b\\\\\"}" }) |body| {
        const got = (try app.prepare(arena, r, req, body)).body;
        const v = (try std.json.parseFromSliceLeaky(std.json.Value, arena, got, .{})).object;
        try testing.expectEqualStrings("ana", v.get("_caller").?.string);
        try testing.expect(v.get("_request").? == .object);
    }
    // What is not one JSON object does not become one by the members put round it.
    for ([_][]const u8{ "", "[]", "{", "{\"a\":1]", "{\"a\":1}}", "{\"a\":1},{\"b\":1}", "{,}", "{\"a\":1,}", "{\"a\":\"}", "{\"a\":\"\\}", "{\"a\":{\"b\":1}", "{\"a\":[1}", "{\"a\"}", "{\"a\":}", "{\"a\":\"}\"}\"}" }) |body| {
        const got = (try app.prepare(arena, r, req, body)).body;
        if (std.json.parseFromSliceLeaky(std.json.Value, arena, got, .{})) |v|
            try testing.expect(v != .object)
        else |_| {}
    }
    for ([_][]const u8{ "{\"_caller\":\"bo\"}", "{\"\\u005fcaller\":\"bo\"}", "{\"a\":1,\"_request\":{}}" }) |body|
        try testing.expectEqualStrings("Reserved input member", (try app.prepare(arena, r, req, body)).refused.title);
}

test "externals: live calls go out with a stable key and are traced; replay reuses them" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var svc: ext_test.Service = .{};
    const app: App = .{ .io = testing.io, .routes = &ext_test.routes, .store = &store, .externals = svc.externals() };

    const res = app.handle(arena, .{ .method = .POST, .path = "/op/test.ext", .body = "{\"n\":1}", .idempotency_key = "k1" });
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqual(@as(usize, 1), svc.calls);
    try testing.expect(std.mem.startsWith(u8, svc.last_key[0..svc.last_key_len], "ext_"));
    const env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{})).object;
    try testing.expectEqualStrings("svc.echo", env.get("data").?.object.get("service").?.string);
    try testing.expectEqual(@as(usize, 1), try store.recordCount());

    const trace_id = env.get("trace").?.string;
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, arena, app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{trace_id}) }).body, .{})).object;
    const effects = doc.get("effects").?.array.items;
    try testing.expectEqual(@as(usize, 2), effects.len);
    try testing.expectEqualStrings("external", effects[1].object.get("kind").?.string);
    try testing.expectEqualStrings("call svc.echo", effects[1].object.get("summary").?.string);

    // Replay hands back the recorded response: no outside call, same decision.
    const record = app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}/replay", .{trace_id}) }).body;
    try testing.expect(std.mem.indexOf(u8, record, "\"externals\":[{\"service\":\"svc.echo\"") != null);
    const replayed = try replay(testing.io, &ext_test.routes, arena, record);
    try testing.expect(replayed.same);
    try testing.expectEqual(@as(usize, 1), svc.calls);

    // The same call with the same Idempotency-Key is replayed, not sent again.
    _ = app.handle(arena, .{ .method = .POST, .path = "/op/test.ext", .body = "{\"n\":1}", .idempotency_key = "k1" });
    try testing.expectEqual(@as(usize, 1), svc.calls);
}

test "externals: a plan calls nothing; its commit runs the call live" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var svc: ext_test.Service = .{};
    const app: App = .{ .io = testing.io, .routes = &ext_test.routes, .store = &store, .externals = svc.externals() };

    const planned = app.handle(arena, .{ .method = .POST, .path = "/op/test.ext", .query = "mode=plan", .body = "{\"n\":2}", .idempotency_key = "p1" });
    try testing.expectEqual(@as(usize, 0), svc.calls);
    const env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, planned.body, .{})).object;
    try testing.expect(env.get("data").?.object.get("planned").?.bool);
    const plan = env.get("plan").?.object;
    try testing.expectEqualStrings("external", plan.get("effects").?.array.items[1].object.get("kind").?.string);

    const commit = app.handle(arena, .{
        .method = .POST,
        .path = "/op/test.ext/commit",
        .body = try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{plan.get("commit_token").?.string}),
        .idempotency_key = "p1",
    });
    try testing.expectEqual(@as(u16, 200), commit.status);
    try testing.expectEqual(@as(usize, 1), svc.calls);
    const committed = (try std.json.parseFromSliceLeaky(std.json.Value, arena, commit.body, .{})).object;
    try testing.expectEqualStrings("svc.echo", committed.get("data").?.object.get("service").?.string);
    try testing.expectEqual(@as(usize, 1), try store.recordCount());
    const commit_key = try arena.dupe(u8, svc.last_key[0..svc.last_key_len]);

    // A live call with the same key would have sent the service the same key.
    var store2 = try Store.open(":memory:");
    defer store2.close();
    var svc2: ext_test.Service = .{};
    const app2: App = .{ .io = testing.io, .routes = &ext_test.routes, .store = &store2, .externals = svc2.externals() };
    _ = app2.handle(arena, .{ .method = .POST, .path = "/op/test.ext", .body = "{\"n\":2}", .idempotency_key = "p1" });
    try testing.expectEqualStrings(commit_key, svc2.last_key[0..svc2.last_key_len]);
}

const money_test = struct {
    /// Moves money through `svc.echo` and answers its response.
    fn handler(c: *const Call) Outcome {
        const response = c.tx.money("svc.echo", c.body, "{\"planned\":true}") catch
            return .{ .err = Problem.framework(500, "internal", "External call failed") };
        return .{ .ok = .{ .data = response } };
    }
    const routes = [_]Route{.{ .name = "test.pay", .call = handler, .idempotency_key_required = true, .gated_effects = &.{.money} }};
};

test "money: Tx.money is listed as a money effect in plans and traces; replay reuses it" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var svc: ext_test.Service = .{};
    const app: App = .{ .io = testing.io, .routes = &money_test.routes, .store = &store, .externals = svc.externals(), .auto_approve = true };

    const planned = app.handle(arena, .{ .method = .POST, .path = "/op/test.pay", .query = "mode=plan", .body = "{\"cents\":5}", .idempotency_key = "m0" });
    try testing.expectEqual(@as(u16, 200), planned.status);
    try testing.expectEqual(@as(usize, 0), svc.calls);
    const plan = (try std.json.parseFromSliceLeaky(std.json.Value, arena, planned.body, .{})).object.get("plan").?.object;
    const planned_effect = plan.get("effects").?.array.items[0].object;
    try testing.expectEqualStrings("money", planned_effect.get("kind").?.string);
    try testing.expectEqualStrings("svc.echo", planned_effect.get("target").?.string);

    const res = app.handle(arena, .{ .method = .POST, .path = "/op/test.pay", .body = "{\"cents\":5}", .idempotency_key = "m1" });
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqual(@as(usize, 1), svc.calls);
    const trace_id = (try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{})).object.get("trace").?.string;
    const doc = (try std.json.parseFromSliceLeaky(std.json.Value, arena, app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{trace_id}) }).body, .{})).object;
    const effect = doc.get("effects").?.array.items[0].object;
    try testing.expectEqualStrings("money", effect.get("kind").?.string);
    try testing.expectEqualStrings("move money via svc.echo", effect.get("summary").?.string);

    const record = app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}/replay", .{trace_id}) }).body;
    try testing.expect(std.mem.indexOf(u8, record, "\"money\":true") != null);
    const replayed = try replay(testing.io, &money_test.routes, arena, record);
    try testing.expect(replayed.same);
    try testing.expectEqual(@as(usize, 1), svc.calls);

    // A record of an ordinary call does not replay as a money call.
    const as_external = try std.mem.replaceOwned(u8, arena, record, ",\"money\":true", "");
    try testing.expect(!(try replay(testing.io, &money_test.routes, arena, as_external)).same);
}

test "externals: a failed or unavailable service fails the call and applies nothing" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var svc: ext_test.Service = .{ .fail = true };
    const app: App = .{ .io = testing.io, .routes = &ext_test.routes, .store = &store, .externals = svc.externals() };
    const res = app.handle(arena, .{ .method = .POST, .path = "/op/test.ext", .body = "{}", .idempotency_key = "f" });
    try testing.expectEqual(@as(u16, 500), res.status);
    try testing.expectEqual(@as(usize, 0), try store.recordCount());

    const none: App = .{ .io = testing.io, .routes = &ext_test.routes, .store = &store };
    try testing.expectEqual(@as(u16, 500), none.handle(arena, .{ .method = .POST, .path = "/op/test.ext", .body = "{}", .idempotency_key = "g" }).status);
}

// REST bindings through App.handle (docs/rest-bindings.md).

const rest_test = struct {
    const thing_fields = [_]rest.Field{ .{ .name = "thing_id", .kind = .string }, .{ .name = "n", .kind = .integer }, .{ .name = "name", .kind = .string } };
    /// Echoes its input; a write: the input with an id derived from the key.
    fn create(c: *const Call) Outcome {
        const id = c.tx.newId("thg") catch return .{ .err = Problem.framework(500, "internal", "oom") };
        const data = std.fmt.allocPrint(c.arena, "{{\"thing_id\":\"{s}\",\"input\":{s}}}", .{ id, c.body }) catch
            return .{ .err = Problem.framework(500, "internal", "oom") };
        return .{ .ok = .{ .data = data } };
    }
    fn get(c: *const Call) Outcome {
        if (std.mem.indexOf(u8, c.body, "\"missing\"") != null) return test_routes.fail(c);
        return .{ .ok = .{ .data = c.body, .next_cursor = if (std.mem.indexOf(u8, c.body, "\"n\":") != null) "next/1" else null } };
    }
    const all = [_]Route{
        .{ .name = "thing.get", .call = get, .http = .{ .method = .GET, .path = "/things/{thing_id}", .fields = &thing_fields, .errors = &.{.{ .code = "customer_not_found", .status = 404 }} } },
        .{ .name = "thing.create", .call = create, .idempotency_key_required = true, .http = .{ .method = .POST, .path = "/things", .status = 201, .location = "/things/{thing_id}", .fields = &thing_fields } },
        .{ .name = "thing.put", .call = create, .idempotency_key_required = true, .http = .{ .method = .PUT, .path = "/things/{thing_id}", .key = .optional, .fields = &thing_fields } },
        .{ .name = "thing.drop", .call = create, .idempotency_key_required = true, .gated_effects = &.{.irreversible}, .http = .{ .method = .DELETE, .path = "/things/{thing_id}", .status = 204, .fields = &thing_fields } },
    };

    fn header(res: Response, name: []const u8) ?[]const u8 {
        for (res.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
        return null;
    }
};

test "REST: GET binds path and query, maps errors, links the trace and the next page" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = testing.io, .routes = &rest_test.all, .store = &store };
    try testing.expect(rest.duplicate(&rest_test.all) == null);

    const ok = app.handle(arena, .{ .method = .GET, .path = "/things/a%2Fb", .query = "n=3" });
    try testing.expectEqual(@as(u16, 200), ok.status);
    try testing.expectEqualStrings("{\"thing_id\":\"a/b\",\"n\":3,\"next_cursor\":\"next/1\"}", ok.body);
    const trace = rest_test.header(ok, "X-Trace-Id").?;
    try testing.expect(std.mem.indexOf(u8, rest_test.header(ok, "Link").?, "rel=\"next\"") != null);
    // The trace names the route the call came in on.
    const t = app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{trace}) });
    try testing.expect(std.mem.indexOf(u8, t.body, "\"http\":{\"method\":\"GET\",\"path\":\"/things/a%2Fb\"}") != null);

    const missing = app.handle(arena, .{ .method = .GET, .path = "/things/missing" });
    try testing.expectEqual(@as(u16, 404), missing.status);
    try testing.expectEqualStrings("application/problem+json", missing.content_type);

    const bad = app.handle(arena, .{ .method = .GET, .path = "/things/x", .query = "n=many" });
    try testing.expectEqual(@as(u16, 400), bad.status);
    try testing.expect(std.mem.indexOf(u8, bad.body, "\"path\":\"/n\"") != null);

    const head = app.handle(arena, .{ .method = .HEAD, .path = "/things/x" });
    try testing.expectEqual(@as(u16, 200), head.status);
    try testing.expectEqualStrings("", head.body);

    const wrong = app.handle(arena, .{ .method = .POST, .path = "/things/x" });
    try testing.expectEqual(@as(u16, 405), wrong.status);
    try testing.expectEqualStrings("GET, PUT, DELETE, HEAD", rest_test.header(wrong, "Allow").?);
    const options = app.handle(arena, .{ .method = .OPTIONS, .path = "/things/x" });
    try testing.expectEqual(@as(u16, 204), options.status);

    // Unbound paths keep the agent 404.
    try testing.expectEqual(@as(u16, 404), app.handle(arena, .{ .method = .GET, .path = "/nothing" }).status);
}

test "REST: POST creates with 201 and Location, replays across both front doors" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = testing.io, .routes = &rest_test.all, .store = &store };

    const no_key = app.handle(arena, .{ .method = .POST, .path = "/things", .body = "{\"name\":\"a\"}" });
    try testing.expectEqual(@as(u16, 428), no_key.status);

    const made = app.handle(arena, .{ .method = .POST, .path = "/things", .body = "{\"name\":\"a\"}", .idempotency_key = "k1" });
    try testing.expectEqual(@as(u16, 201), made.status);
    const id = (try std.json.parseFromSliceLeaky(std.json.Value, arena, made.body, .{})).object.get("thing_id").?.string;
    try testing.expectEqualStrings(try std.fmt.allocPrint(arena, "/things/{s}", .{id}), rest_test.header(made, "Location").?);

    // The same key at POST /op/thing.create replays the call as an envelope ...
    const env = app.handle(arena, .{ .method = .POST, .path = "/op/thing.create", .body = "{\"name\":\"a\"}", .idempotency_key = "k1" });
    try testing.expect(env.replayed);
    try testing.expect(std.mem.indexOf(u8, env.body, id) != null);
    // ... and REST replays it as REST.
    const again = app.handle(arena, .{ .method = .POST, .path = "/things", .body = "{\"name\":\"a\"}", .idempotency_key = "k1" });
    try testing.expect(again.replayed);
    try testing.expectEqual(@as(u16, 201), again.status);

    // A plan: nothing applied, a commit token for /op/{name}/commit.
    const plan = app.handle(arena, .{ .method = .POST, .path = "/things", .query = "mode=plan", .body = "{\"name\":\"b\"}", .idempotency_key = "k2" });
    try testing.expectEqual(@as(u16, 200), plan.status);
    try testing.expect(std.mem.indexOf(u8, plan.body, "\"commit\":\"/op/thing.create/commit\"") != null);
}

test "REST: optional keys, body conflicts, the approval gate" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = testing.io, .routes = &rest_test.all, .store = &store };

    // Without a key each PUT is its own call, with its own derived id.
    const a = app.handle(arena, .{ .method = .PUT, .path = "/things/t1", .body = "{\"name\":\"x\"}" });
    const b = app.handle(arena, .{ .method = .PUT, .path = "/things/t1", .body = "{\"name\":\"x\"}" });
    try testing.expectEqual(@as(u16, 200), a.status);
    try testing.expect(!std.mem.eql(u8, a.body, b.body));

    const clash = app.handle(arena, .{ .method = .PUT, .path = "/things/t1", .body = "{\"thing_id\":\"t2\"}" });
    try testing.expectEqual(@as(u16, 400), clash.status);
    try testing.expect(std.mem.indexOf(u8, clash.body, "\"path\":\"/thing_id\"") != null);

    const gated = app.handle(arena, .{ .method = .DELETE, .path = "/things/t1", .idempotency_key = "d1" });
    try testing.expectEqual(@as(u16, 202), gated.status);
    try testing.expect(std.mem.startsWith(u8, rest_test.header(gated, "Location").?, "/_agent/approvals/ap_"));
    const id = rest_test.header(gated, "Location").?["/_agent/approvals/".len..];
    _ = try app.decide(arena, id, true, null);
    const done = app.handle(arena, .{ .method = .DELETE, .path = "/things/t1", .idempotency_key = "d1" });
    try testing.expectEqual(@as(u16, 204), done.status);
    try testing.expect(done.replayed);
    try testing.expectEqualStrings("", done.body);

    const with_body = app.handle(arena, .{ .method = .DELETE, .path = "/things/t1", .body = "{}", .idempotency_key = "d2" });
    try testing.expectEqual(@as(u16, 400), with_body.status);
}

const auth_test = struct {
    /// Registers `{"name"}`: issues a credential for it and tells everyone.
    fn register(c: *const Call) Outcome {
        const v = std.json.parseFromSliceLeaky(std.json.Value, c.arena, c.body, .{}) catch return .{ .err = Problem.framework(400, "invalid_input", "json") };
        const name = v.object.get("name").?.string;
        const token = c.tx.issueCredential(name) catch return .{ .err = Problem.framework(500, "internal", "issue") };
        c.tx.notify(null, "{\"type\":\"market\"}") catch return .{ .err = Problem.framework(500, "internal", "notify") };
        c.tx.notify(name, "{\"type\":\"inbox\"}") catch return .{ .err = Problem.framework(500, "internal", "notify") };
        return .{ .ok = .{ .data = std.fmt.allocPrint(c.arena, "{{\"token\":\"{s}\"}}", .{token}) catch return .{ .err = Problem.framework(500, "internal", "oom") } } };
    }
    fn echo(c: *const Call) Outcome {
        return .{ .ok = .{ .data = c.body } };
    }
    const routes = [_]Route{
        .{ .name = "test.register", .call = register, .idempotency_key_required = true },
        .{ .name = "test.me", .call = echo, .auth = .required, .context = .{ .request = true, .presence = true } },
        .{ .name = "test.maybe", .call = echo, .auth = .optional },
    };
};

test "a credential that could not be checked is a 500 to retry, not a 401" {
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = testing.io, .routes = &auth_test.routes, .store = &store };
    try store.saveCredential(arena, "tok", "ana", 1);
    const tok: TestHeaders = .{ .pairs = &.{.{ "authorization", "Bearer tok" }} };
    const me: Request = .{ .method = .POST, .path = "/op/test.me", .body = "{}", .headers = tok.headers() };
    try testing.expectEqual(@as(u16, 200), app.handle(arena, me).status);
    try store.db.exec("ALTER TABLE credentials RENAME TO gone");
    const failed = app.handle(arena, me);
    try testing.expectEqual(@as(u16, 500), failed.status);
    try testing.expect(std.mem.indexOf(u8, failed.body, "\"retryable\":true") != null);
    try store.db.exec("ALTER TABLE gone RENAME TO credentials");
    try testing.expectEqual(@as(u16, 200), app.handle(arena, me).status);
    try testing.expectEqual(@as(u16, 401), app.handle(arena, .{ .method = .POST, .path = "/op/test.me", .body = "{}" }).status);
}

test "calls are forgotten after the retry window; pending work and recent calls are not" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var sim: Sim = .init(1);
    var store = try Store.open(":memory:");
    defer store.close();
    const routes = [_]Route{
        .{ .name = "test.write", .call = auth_test.echo, .idempotency_key_required = true, .cost = 1 },
        .{ .name = "test.job", .call = auth_test.echo, .idempotency_key_required = true, .job = true },
        .{ .name = "test.gated", .call = auth_test.echo, .idempotency_key_required = true, .gated_effects = &.{.irreversible} },
    };
    var app: App = .{ .io = sim.io(), .routes = &routes, .store = &store, .cost_budget = .{ .units = 100 } };
    const T = struct {
        app: *const App,
        arena: std.mem.Allocator,
        fn post(t: @This(), path: []const u8, query: []const u8, key: []const u8, body: []const u8) Response {
            return t.app.handle(t.arena, .{ .method = .POST, .path = path, .query = query, .body = body, .idempotency_key = key, .caller = "10.0.0.1" });
        }
        fn count(t: @This(), comptime table: []const u8) !i64 {
            const st = try t.app.store.db.prepare("SELECT count(*) FROM " ++ table);
            defer st.deinit();
            _ = try st.step();
            return st.int(0);
        }
        fn counts(t: @This()) ![5]i64 {
            return .{ try t.count("idempotency"), try t.count("jobs"), try t.count("approvals"), try t.count("plans"), try t.count("budgets") };
        }
        fn token(t: @This(), path: []const u8, key: []const u8) ![]const u8 {
            const v = try std.json.parseFromSliceLeaky(std.json.Value, t.arena, t.post(path, "mode=plan", key, "{}").body, .{});
            return std.fmt.allocPrint(t.arena, "{{\"commit_token\":\"{s}\"}}", .{v.object.get("plan").?.object.get("commit_token").?.string});
        }
    };
    const t: T = .{ .app = &app, .arena = arena };
    const day = std.time.ns_per_day;

    _ = t.post("/op/test.write", "", "w1", "{}");
    _ = t.post("/op/test.job", "", "j1", "{}");
    try testing.expectEqual(@as(usize, 1), try app.runJobs(testing.allocator));
    _ = t.post("/op/test.gated", "", "g1", "{}");
    _ = try t.token("/op/test.write", "p1"); // never committed
    // A commit's job that the worker has not run yet needs its plan.
    try testing.expectEqual(@as(u16, 202), t.post("/op/test.job/commit", "", "p2", try t.token("/op/test.job", "p2")).status);
    try testing.expectEqual([5]i64{ 2, 2, 1, 2, 1 }, try t.counts());

    // Two days on: the unused plan and the budget window are gone.
    sim.advance(2 * day);
    try testing.expect(!try app.prune());
    try testing.expectEqual([5]i64{ 2, 2, 1, 1, 0 }, try t.counts());

    // At 29 days retries still replay.
    sim.advance(27 * day);
    try testing.expect(!try app.prune());
    try testing.expect(t.post("/op/test.write", "", "w1", "{}").replayed);
    _ = t.post("/op/test.write", "", "w2", "{}");

    // At 32 days the first calls are forgotten; the queued job and the later call stay.
    sim.advance(3 * day);
    try testing.expect(!try app.prune());
    try testing.expectEqual([5]i64{ 1, 1, 0, 1, 0 }, try t.counts());
    try testing.expect(t.post("/op/test.write", "", "w2", "{}").replayed);
    const again = t.post("/op/test.write", "", "w1", "{}");
    try testing.expectEqual(@as(u16, 200), again.status);
    try testing.expect(!again.replayed);
    // The queued job still runs, however late.
    try testing.expectEqual(@as(usize, 1), try app.runJobs(testing.allocator));
    const row = (try store_mod.jobFor(&store, arena, "test.job", "p2")).?;
    try testing.expectEqualStrings("succeeded", row.status);

    // Rows from before they carried a time count from the first prune.
    try store.db.run("UPDATE idempotency SET created_ns = 0", .{});
    try testing.expect(!try app.prune());
    try testing.expect(t.post("/op/test.write", "", "w2", "{}").replayed);
    sim.advance(31 * day);
    app.retry_window_ns = 0; // forever
    try testing.expect(!try app.prune());
    try testing.expect(t.post("/op/test.write", "", "w2", "{}").replayed);
    app.retry_window_ns = default_retry_window_ns;
    try testing.expect(!try app.prune());
    try testing.expectEqual(@as(i64, 0), try t.count("idempotency"));

    // A big backlog goes in batches.
    for (0..Store.prune_batch + 1) |i| try store.remember("test.write", try std.fmt.allocPrint(arena, "b{d}", .{i}), 1, .{ .input_hash = "", .status = 200, .response = "" });
    try testing.expect(try app.prune());
    try testing.expectEqual(@as(i64, 1), try t.count("idempotency"));
    try testing.expect(!try app.prune());
    try testing.expectEqual(@as(i64, 0), try t.count("idempotency"));
}

test "documents of a call made with a credential are its caller's only" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const routes = auth_test.routes ++ [_]Route{
        .{ .name = "test.job", .call = auth_test.echo, .auth = .required, .idempotency_key_required = true, .job = true },
        .{ .name = "test.gated", .call = auth_test.echo, .auth = .optional, .idempotency_key_required = true, .gated_effects = &.{.irreversible} },
        .{ .name = "test.open", .call = auth_test.echo },
    };
    const app: App = .{ .io = testing.io, .routes = &routes, .store = &store };
    const T = struct {
        app: *const App,
        arena: std.mem.Allocator,
        const Obj = std.json.ObjectMap;

        fn register(t: @This(), name: []const u8) ![]const u8 {
            const body = try std.fmt.allocPrint(t.arena, "{{\"name\":\"{s}\"}}", .{name});
            const env = try t.call("test.register", null, name, body);
            return std.fmt.allocPrint(t.arena, "Bearer {s}", .{env.get("data").?.object.get("token").?.string});
        }
        fn headers(t: @This(), who: ?[]const u8) !Headers {
            const pairs = try t.arena.alloc([2][]const u8, if (who == null) 0 else 1);
            if (who) |w| pairs[0] = .{ "authorization", w };
            const h = try t.arena.create(TestHeaders);
            h.* = .{ .pairs = pairs };
            return h.headers();
        }
        fn call(t: @This(), op: []const u8, who: ?[]const u8, key: ?[]const u8, body: []const u8) !Obj {
            const res = t.app.handle(t.arena, .{ .method = .POST, .path = try std.fmt.allocPrint(t.arena, "/op/{s}", .{op}), .body = body, .idempotency_key = key, .headers = try t.headers(who) });
            return (try std.json.parseFromSliceLeaky(std.json.Value, t.arena, res.body, .{})).object;
        }
        fn status(t: @This(), path: []const u8, who: ?[]const u8) !u16 {
            const res = t.app.handle(t.arena, .{ .method = .GET, .path = path, .headers = try t.headers(who) });
            if (res.status == 404) try testing.expect(std.mem.indexOf(u8, res.body, "secret") == null);
            return res.status;
        }
        /// `path` is ann's: bob and a caller without a credential get what a missing
        /// document answers.
        fn annOnly(t: @This(), path: []const u8, ann: []const u8, bob: []const u8) !void {
            try testing.expectEqual(@as(u16, 200), try t.status(path, ann));
            try testing.expectEqual(@as(u16, 404), try t.status(path, bob));
            try testing.expectEqual(@as(u16, 404), try t.status(path, null));
            try testing.expectEqual(@as(u16, 404), try t.status(path, "Bearer nonsense"));
        }
        fn traceOf(t: @This(), env: Obj) ![]const u8 {
            return std.fmt.allocPrint(t.arena, "/_agent/trace/{s}", .{env.get("trace").?.string});
        }
    };
    const t: T = .{ .app = &app, .arena = arena };
    const ann = try t.register("ann");
    const bob = try t.register("bob");
    const body = "{\"note\":\"secret\"}";

    const me = try t.traceOf(try t.call("test.me", ann, null, body));
    try t.annOnly(me, ann, bob);
    try t.annOnly(try std.fmt.allocPrint(arena, "{s}/replay", .{me}), ann, bob);
    // The operator reads any trace.
    try testing.expect((try app.traceDoc(arena, me["/_agent/trace/".len..], .contract)) != null);

    // A job: queued, then run by the worker, whose trace is ann's too.
    const started = try t.call("test.job", ann, "j1", body);
    const job_url = started.get("job").?.string;
    try t.annOnly(try t.traceOf(started), ann, bob);
    try t.annOnly(job_url, ann, bob);
    // While it runs, the running board answers.
    const row = (try store_mod.loadJob(&store, arena, job_url["/_agent/jobs/".len..])).?;
    store.running.start(testing.io, row);
    try t.annOnly(job_url, ann, bob);
    store.running.finish(testing.io, row.id);
    try testing.expectEqual(@as(usize, 1), try app.runJobs(testing.allocator));
    try t.annOnly(job_url, ann, bob);
    const ran = (try store_mod.loadJob(&store, arena, row.id)).?;
    try t.annOnly(try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{ran.trace}), ann, bob);

    // An approval, before and after a human decides it.
    const gated = try t.call("test.gated", ann, "g1", body);
    const ap_url = gated.get("approval").?.string;
    try t.annOnly(ap_url, ann, bob);
    _ = try app.decide(arena, ap_url["/_agent/approvals/".len..], true, null);
    try t.annOnly(ap_url, ann, bob);

    // A refused call keeps its body in the trace: it is its sender's as well.
    try t.annOnly(try t.traceOf(try t.call("test.job", ann, null, body)), ann, bob);
    const forged = try t.call("test.me", bob, null, "{\"_caller\":\"ann\",\"note\":\"secret\"}");
    try t.annOnly(try t.traceOf(forged), bob, ann);

    // A plan and its commit.
    const plan = app.handle(arena, .{ .method = .POST, .path = "/op/test.maybe", .query = "mode=plan", .body = body, .headers = try t.headers(ann) });
    const token = (try std.json.parseFromSliceLeaky(std.json.Value, arena, plan.body, .{})).object.get("plan").?.object.get("commit_token").?.string;
    const commit = try t.call("test.maybe/commit", ann, null, try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{token}));
    try testing.expect(commit.get("ok").?.bool);
    try t.annOnly(try t.traceOf(commit), ann, bob);

    try t.annOnly(try t.traceOf(try t.call("test.maybe/commit", ann, null, "{\"commit_token\":\"ct_secret\"}")), ann, bob);

    // Without a credential, or for ops that take none, whoever has the id may read.
    try testing.expectEqual(@as(u16, 200), try t.status(try t.traceOf(try t.call("test.maybe", null, null, body)), bob));
    try testing.expectEqual(@as(u16, 200), try t.status(try t.traceOf(try t.call("test.open", ann, null, body)), null));
}

test "CORS: preflight answers 204; other answers carry the allowed origin" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    const app: App = .{ .io = testing.io, .routes = &test_routes.all, .store = &store, .cors = .{ .origins = &.{"https://app.example"} } };
    const pre: TestHeaders = .{ .pairs = &.{.{ "access-control-request-method", "POST" }} };
    const res = app.handle(arena, .{ .method = .OPTIONS, .path = "/op/test.echo", .origin = "https://app.example", .headers = pre.headers() });
    try testing.expectEqual(@as(u16, 204), res.status);
    try testing.expectEqualStrings("https://app.example", headerValue(res, "Access-Control-Allow-Origin").?);
    try testing.expect(headerValue(res, "Access-Control-Allow-Methods") != null);

    const ok = app.handle(arena, .{ .method = .POST, .path = "/op/test.echo", .body = "{}", .origin = "https://app.example" });
    try testing.expectEqual(@as(u16, 200), ok.status);
    try testing.expectEqualStrings("https://app.example", headerValue(ok, "Access-Control-Allow-Origin").?);
    const other = app.handle(arena, .{ .method = .POST, .path = "/op/test.echo", .body = "{}", .origin = "https://evil.example" });
    try testing.expect(headerValue(other, "Access-Control-Allow-Origin") == null);
}

fn headerValue(res: Response, name: []const u8) ?[]const u8 {
    for (res.headers) |h| if (std.ascii.eqlIgnoreCase(h.name, name)) return h.value;
    return null;
}

test "credentials: issued, required, injected as _caller, redacted in traces; notices reach the hub" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var hub: live_mod.Hub = .init(testing.io, testing.allocator, .{});
    defer hub.deinit();
    var all: live_mod.Outbox = .{ .io = testing.io, .gpa = testing.allocator };
    defer all.deinit();
    var bob: live_mod.Outbox = .{ .io = testing.io, .gpa = testing.allocator };
    defer bob.deinit();
    const c1 = try hub.join("", all.sink());
    const c2 = try hub.join("other", bob.sink());
    const app: App = .{ .io = testing.io, .routes = &auth_test.routes, .store = &store, .hub = &hub, .live = .{} };

    // A plan issues nothing.
    const plan = app.handle(arena, .{ .method = .POST, .path = "/op/test.register", .query = "mode=plan", .body = "{\"name\":\"ann\"}", .idempotency_key = "r1" });
    try testing.expectEqual(@as(u16, 200), plan.status);
    try testing.expect(std.mem.indexOf(u8, plan.body, "call credential.issue") != null);

    const reg = app.handle(arena, .{ .method = .POST, .path = "/op/test.register", .body = "{\"name\":\"ann\"}", .idempotency_key = "r1" });
    try testing.expectEqual(@as(u16, 200), reg.status);
    const env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, reg.body, .{})).object;
    const token = env.get("data").?.object.get("token").?.string;
    try testing.expectEqual(@as(usize, 64), token.len);

    // The trace is ann's, and shows no token, nor does a retry's.
    const trace_path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}", .{env.get("trace").?.string});
    try testing.expectEqual(@as(u16, 404), app.handle(arena, .{ .method = .GET, .path = trace_path }).status);
    const anns: TestHeaders = .{ .pairs = &.{.{ "authorization", try std.fmt.allocPrint(arena, "Bearer {s}", .{token}) }} };
    const again = app.handle(arena, .{ .method = .POST, .path = "/op/test.register", .body = "{\"name\":\"ann\"}", .idempotency_key = "r1" });
    const again_env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, again.body, .{})).object;
    try testing.expectEqualStrings(token, again_env.get("data").?.object.get("token").?.string);
    for ([_][]const u8{ "", "/replay" }) |end| {
        const path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}{s}", .{ again_env.get("trace").?.string, end });
        try testing.expectEqual(@as(u16, 404), app.handle(arena, .{ .method = .GET, .path = path }).status);
        try testing.expect(std.mem.indexOf(u8, app.handle(arena, .{ .method = .GET, .path = path, .headers = anns.headers() }).body, token) == null);
    }
    const doc = app.handle(arena, .{ .method = .GET, .path = trace_path, .headers = anns.headers() }).body;
    try testing.expect(std.mem.indexOf(u8, doc, token) == null);
    try testing.expect(std.mem.indexOf(u8, doc, "call credential.issue") != null);
    const record = app.handle(arena, .{ .method = .GET, .path = try std.fmt.allocPrint(arena, "/_agent/trace/{s}/replay", .{env.get("trace").?.string}), .headers = anns.headers() }).body;
    try testing.expect(std.mem.indexOf(u8, record, token) == null);
    try testing.expect(std.mem.indexOf(u8, record, "<credential>") != null);

    // Notices: hello + online on join, then the broadcast; "inbox" went to ann only.
    const got = all.take();
    defer {
        for (got) |m| testing.allocator.free(m);
        testing.allocator.free(got);
    }
    try testing.expectEqualStrings("{\"type\":\"market\"}", got[got.len - 1]);
    const got_b = bob.take();
    defer {
        for (got_b) |m| testing.allocator.free(m);
        testing.allocator.free(got_b);
    }
    try testing.expectEqualStrings("{\"type\":\"market\"}", got_b[got_b.len - 1]);

    // Required auth: 401 without a credential, and with an unknown one.
    try testing.expectEqual(@as(u16, 401), app.handle(arena, .{ .method = .POST, .path = "/op/test.me", .body = "{}" }).status);
    const bad: TestHeaders = .{ .pairs = &.{.{ "authorization", "Bearer nope" }} };
    try testing.expectEqual(@as(u16, 401), app.handle(arena, .{ .method = .POST, .path = "/op/test.me", .body = "{}", .headers = bad.headers() }).status);

    // With it, the op sees `_caller` and `_request`.
    const good: TestHeaders = .{ .pairs = &.{.{ "authorization", try std.fmt.allocPrint(arena, "Bearer {s}", .{token}) }} };
    const me = app.handle(arena, .{ .method = .POST, .path = "/op/test.me", .body = "{\"x\":1}", .headers = good.headers(), .caller = "203.0.113.4" });
    try testing.expectEqual(@as(u16, 200), me.status);
    const data = (try std.json.parseFromSliceLeaky(std.json.Value, arena, me.body, .{})).object.get("data").?.object;
    try testing.expectEqualStrings("ann", data.get("_caller").?.string);
    try testing.expectEqual(@as(i64, 1), data.get("x").?.integer);
    const rq = data.get("_request").?.object;
    try testing.expectEqualStrings("203.0.113.4", rq.get("client_ip").?.string);
    try testing.expectEqual(@as(i64, 2), rq.get("online").?.integer);

    // Optional auth: null caller without a credential; a client may not send `_caller`.
    const anon = app.handle(arena, .{ .method = .POST, .path = "/op/test.maybe", .body = "{}" });
    try testing.expect(std.mem.indexOf(u8, anon.body, "\"_caller\":null") != null);
    try testing.expectEqual(@as(u16, 400), app.handle(arena, .{ .method = .POST, .path = "/op/test.maybe", .body = "{\"_caller\":\"ann\"}" }).status);

    hub.leave(c1);
    hub.leave(c2);
}

/// Trusted public files served after API routing.
pub const Site = @import("site.zig").Site;

/// Ops on invoices whose service answers only when the test says so.
const outside_test = struct {
    const Service = struct {
        entered: std.Io.Semaphore = .{},
        answer: std.Io.Semaphore = .{},
        calls: std.atomic.Value(usize) = .init(0),
        fail: bool = false,

        fn call(ctx: ?*const anyopaque, req: ExternalRequest) anyerror![]const u8 {
            const s: *Service = @ptrCast(@alignCast(@constCast(ctx.?)));
            _ = s.calls.fetchAdd(1, .monotonic);
            s.entered.post(req.io);
            try s.answer.wait(req.io);
            if (s.fail) return error.Down;
            return "{\"ok\":true}";
        }
    };

    const In = struct { id: []const u8, then: []const u8 = "" };
    const paid = "{\"paid\":true}";
    const unpaid = "{\"paid\":false}";

    fn input(c: *const Call) !In {
        return std.json.parseFromSliceLeaky(In, c.arena, c.body, .{});
    }

    fn failed(err: anyerror) Outcome {
        return .{ .err = Problem.framework(500, "internal", @errorName(err)) };
    }

    /// Charge for an unpaid invoice, then mark it (and with `then`, another) paid.
    fn pay(c: *const Call) Outcome {
        return payOr(c) catch |e| failed(e);
    }
    fn payOr(c: *const Call) !Outcome {
        const in = try input(c);
        const inv = (try c.tx.get("invoice", in.id)) orelse return .{ .err = Problem.framework(404, "not_found", "No invoice") };
        if (std.mem.eql(u8, inv, paid)) return .{ .err = Problem.framework(409, "already_paid", "Already paid") };
        _ = try c.tx.external("pay", c.body, "{}");
        try c.tx.update("invoice", in.id, paid);
        if (in.then.len > 0) try c.tx.update("invoice", in.then, paid);
        return .{ .ok = .{ .data = "{}" } };
    }

    /// A token and random bytes that the outside call is told: they must survive it.
    fn invite(c: *const Call) Outcome {
        return inviteOr(c) catch |e| failed(e);
    }
    fn inviteOr(c: *const Call) !Outcome {
        const token = try c.tx.issueCredential("ana");
        const code = try c.tx.randomBytes(4);
        const told = try std.json.Stringify.valueAlloc(c.arena, .{ token, code }, .{});
        _ = try c.tx.external("mail", told, "{}");
        return .{ .ok = .{ .data = told } };
    }

    fn touch(c: *const Call) Outcome {
        const in = input(c) catch |e| return failed(e);
        c.tx.update("invoice", in.id, unpaid) catch |e| return failed(e);
        return .{ .ok = .{ .data = "{}" } };
    }
    fn read(c: *const Call) Outcome {
        const in = input(c) catch |e| return failed(e);
        return .{ .ok = .{ .data = (c.tx.get("invoice", in.id) catch |e| return failed(e)) orelse "null" } };
    }
    const routes = [_]Route{
        .{ .name = "pay", .call = pay, .idempotency_key_required = true, .cost = 1 },
        .{ .name = "invite", .call = invite, .idempotency_key_required = true },
        .{ .name = "pay_job", .call = pay, .idempotency_key_required = true, .job = true },
        .{ .name = "read_job", .call = read, .job = true },
        .{ .name = "touch", .call = touch, .idempotency_key_required = true },
        .{ .name = "read", .call = read },
    };

    const World = struct {
        arena_state: std.heap.ArenaAllocator = .init(testing.allocator),
        store: Store,
        svc: Service = .{},

        fn init() !World {
            var w: World = .{ .store = try Store.open(":memory:") };
            for ([_][]const u8{ "a", "b", "c" }) |id| try w.store.put("invoice", id, unpaid);
            return w;
        }
        fn deinit(w: *World) void {
            w.store.close();
            w.arena_state.deinit();
        }
        fn app(w: *World) App {
            return .{ .io = testing.io, .routes = &routes, .store = &w.store, .externals = .{ .ctx = &w.svc, .call = Service.call } };
        }
        fn start(w: *World, comptime op: []const u8, body: []const u8, key: []const u8) !std.Io.Future(u16) {
            return testing.io.concurrent(send, .{ w, "/op/" ++ op, body, key });
        }
        fn send(w: *World, path: []const u8, body: []const u8, key: []const u8) u16 {
            var state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
            defer state.deinit();
            const a = w.app();
            return a.handle(state.allocator(), .{ .method = .POST, .path = path, .body = body, .idempotency_key = key }).status;
        }
        fn invoice(w: *World, id: []const u8) ![]const u8 {
            w.store.mutex.lockUncancelable(testing.io);
            defer w.store.mutex.unlock(testing.io);
            var tx: Tx = .{ .store = &w.store, .arena = w.arena_state.allocator(), .mode = .plan, .op = "", .id_seed = "" };
            return (try tx.get("invoice", id)).?;
        }
        /// Until `n` calls wait for claims.
        fn awaitBlocked(w: *World, n: usize) !void {
            while (w.store.claims.released.state.load(.monotonic).waiters < n) try testing.io.sleep(.fromMilliseconds(1), .awake);
        }
    };
};

test "outside calls: reads and unrelated writes go on; the same record and the same key wait" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const io = testing.io;
    var first = try w.start("pay", "{\"id\":\"a\"}", "k1");
    try w.svc.entered.wait(io);
    // The store is free: these would hang for good otherwise.
    try testing.expectEqual(@as(u16, 200), w.send("/op/read", "{\"id\":\"a\"}", ""));
    try testing.expectEqual(@as(u16, 200), w.send("/op/touch", "{\"id\":\"b\"}", "t1"));

    var retry = try w.start("pay", "{\"id\":\"a\"}", "k1");
    var other = try w.start("pay", "{\"id\":\"a\"}", "k2");
    var write = try w.start("touch", "{\"id\":\"a\"}", "t2");
    try w.awaitBlocked(3);
    try testing.expectEqualStrings(outside_test.unpaid, try w.invoice("a"));
    w.svc.answer.post(io);
    try testing.expectEqual(@as(u16, 200), first.await(io));
    try testing.expectEqual(@as(u16, 200), retry.await(io));
    // "touch" sets it back to unpaid: whichever of the two was first, never two charges
    // for one unpaid state.
    w.svc.answer.post(io);
    try testing.expectEqual(@as(u16, 200), write.await(io));
    const again = other.await(io);
    try testing.expect(again == 409 or again == 200);
    try testing.expectEqual(@as(usize, if (again == 200) 2 else 1), w.svc.calls.load(.monotonic));
    try testing.expectEqual(@as(?*claims_mod.Holder, null), w.store.claims.first);
}

test "outside calls: many payments of the same invoices charge each once" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const io = testing.io;
    w.svc.answer = .{ .permits = 1000 };
    var calls: [24]std.Io.Future(u16) = undefined;
    for (&calls, 0..) |*c, i| {
        const body = ([_][]const u8{ "{\"id\":\"a\"}", "{\"id\":\"b\"}", "{\"id\":\"c\"}" })[i % 3];
        c.* = try w.start("pay", body, try std.fmt.allocPrint(w.arena_state.allocator(), "k{d}", .{i}));
    }
    var ok: usize = 0;
    for (&calls) |*c| switch (c.await(io)) {
        200 => ok += 1,
        409 => {},
        else => return error.TestUnexpectedResult,
    };
    try testing.expectEqual(@as(usize, 3), ok);
    try testing.expectEqual(@as(usize, 3), w.svc.calls.load(.monotonic));
}

test "outside calls: two that need each other's records end; the refused one can be retried" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const io = testing.io;
    var one = try w.start("pay", "{\"id\":\"a\",\"then\":\"b\"}", "k1");
    var two = try w.start("pay", "{\"id\":\"b\",\"then\":\"a\"}", "k2");
    try w.svc.entered.wait(io);
    try w.svc.entered.wait(io);
    w.svc.answer.post(io);
    w.svc.answer.post(io);
    const s1 = one.await(io);
    const s2 = two.await(io);
    try testing.expectEqual(@as(u16, 700), s1 + s2);
    try testing.expectEqualStrings(outside_test.paid, try w.invoice("a"));
    try testing.expectEqualStrings(outside_test.paid, try w.invoice("b"));
    const key: []const u8, const body: []const u8 = if (s1 == 500) .{ "k1", "{\"id\":\"a\",\"then\":\"b\"}" } else .{ "k2", "{\"id\":\"b\",\"then\":\"a\"}" };
    try testing.expectEqual(@as(u16, 409), w.send("/op/pay", body, key));
}

test "outside calls: a budget is not spent twice; a failed service applies nothing" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const io = testing.io;
    const arena = w.arena_state.allocator();
    var app = w.app();
    app.cost_budget = .{ .units = 1 };
    const handle = struct {
        fn f(a: App, state: std.mem.Allocator, body: []const u8, key: []const u8) u16 {
            return a.handle(state, .{ .method = .POST, .path = "/op/pay", .body = body, .idempotency_key = key, .caller = "ana" }).status;
        }
    }.f;
    var second_arena: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer second_arena.deinit();
    var first = try io.concurrent(handle, .{ app, arena, "{\"id\":\"a\"}", "k1" });
    try w.svc.entered.wait(io);
    var second = try io.concurrent(handle, .{ app, second_arena.allocator(), "{\"id\":\"b\"}", "k2" });
    try w.awaitBlocked(1);
    w.svc.answer.post(io);
    try testing.expectEqual(@as(u16, 200), first.await(io));
    try testing.expectEqual(@as(u16, 429), second.await(io));

    w.svc.fail = true;
    w.svc.answer.post(io);
    try testing.expectEqual(@as(u16, 500), w.send("/op/pay", "{\"id\":\"c\"}", "k3"));
    try testing.expectEqualStrings(outside_test.unpaid, try w.invoice("c"));
    w.svc.fail = false;
    w.svc.answer.post(io);
    try testing.expectEqual(@as(u16, 200), w.send("/op/pay", "{\"id\":\"c\"}", "k3"));
}

test "outside calls: a token and random bytes are the same after the call, and the trace replays" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const arena = w.arena_state.allocator();
    w.svc.answer = .{ .permits = 10 };
    const app = w.app();
    const res = app.handle(arena, .{ .method = .POST, .path = "/op/invite", .body = "{}", .idempotency_key = "k" });
    try testing.expectEqual(@as(u16, 200), res.status);
    try testing.expectEqual(@as(usize, 1), w.svc.calls.load(.monotonic));
    const env = (try std.json.parseFromSliceLeaky(std.json.Value, arena, res.body, .{})).object;
    const token = env.get("data").?.array.items[0].string;
    try testing.expectEqualStrings("ana", (try w.store.credential(arena, token)).?.subject);

    const paid = app.handle(arena, .{ .method = .POST, .path = "/op/pay", .body = "{\"id\":\"a\"}", .idempotency_key = "p" });
    const trace = (try std.json.parseFromSliceLeaky(std.json.Value, arena, paid.body, .{})).object.get("trace").?.string;
    const r = try replay(testing.io, &outside_test.routes, arena, (try app.traceDoc(arena, trace, .replay)).?);
    try testing.expect(r.same);
    try testing.expectEqual(@as(usize, 2), w.svc.calls.load(.monotonic));
}

test "migrations: a plan made before one is not applied after it, by its caller or by a job" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    var svc: ext_test.Service = .{};
    const app: App = .{ .io = testing.io, .routes = &resume_test.routes, .store = &store, .externals = svc.externals() };
    const queued = try resume_test.commit(&app, arena, "test.send");
    const planned = app.handle(arena, .{ .method = .POST, .path = "/op/test.send", .query = "mode=plan", .body = "{\"n\":2}", .idempotency_key = "later" });
    const token = (try std.json.parseFromSliceLeaky(std.json.Value, arena, planned.body, .{})).object.get("plan").?.object.get("commit_token").?.string;

    const same = struct {
        fn f(_: ?*const anyopaque, _: std.mem.Allocator, _: []const u8, record: []const u8) anyerror!?[]const u8 {
            return record;
        }
    }.f;
    try migrateStore(testing.allocator, &store, &.{.{ .name = "m", .table = "things", .change = same }}, 1);

    const late = app.handle(arena, .{ .method = .POST, .path = "/op/test.send/commit", .body = try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{token}), .idempotency_key = "later" });
    try testing.expectEqual(@as(u16, 410), late.status);
    try testing.expect(std.mem.indexOf(u8, late.body, "were migrated") != null);
    _ = try app.runJobs(testing.allocator);
    try testing.expectEqual(@as(u16, 410), app.handle(arena, queued).status);
    try testing.expectEqual(@as(usize, 0), svc.calls);
    try testing.expectEqual(@as(usize, 0), try store.recordCount());
}

test "metrics and health: counted by op, outside call and job; the token; a database migrated away" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const arena = w.arena_state.allocator();
    w.svc.answer = .{ .permits = 10 };
    var m = try metrics.Metrics.init(testing.io, testing.allocator, &outside_test.routes);
    defer m.deinit();
    var app = w.app();
    app.metrics = &m;
    app.metrics_options = .{ .token = "t" };
    _ = app.handle(arena, .{ .method = .POST, .path = "/op/pay", .body = "{\"id\":\"a\"}", .idempotency_key = "1" });
    _ = app.handle(arena, .{ .method = .POST, .path = "/op/pay", .body = "{\"id\":\"a\"}", .idempotency_key = "2" });
    _ = app.handle(arena, .{ .method = .POST, .path = "/op/made.up", .body = "{}" });
    try testing.expectEqual(@as(u16, 401), app.handle(arena, .{ .method = .GET, .path = "/metrics" }).status);
    app.metrics_options = .{};
    const page = app.handle(arena, .{ .method = .GET, .path = "/metrics" }).body;
    for ([_][]const u8{
        "bifrost_calls_total{op=\"pay\",mode=\"live\",status=\"2xx\"} 1\n",
        "bifrost_calls_total{op=\"pay\",mode=\"live\",status=\"4xx\"} 1\n",
        "bifrost_outside_calls_total{service=\"pay\",outcome=\"ok\"} 1\n",
        "bifrost_store_wait_seconds_count 2\n",
        // The first call held the lock before and after its outside call, the second once,
        // and each of the three to save its trace.
        "bifrost_store_hold_seconds_count 6\n",
        "bifrost_http_responses_total{status=\"404\"} 1\n",
        "bifrost_http_responses_total{status=\"401\"} 1\n",
        "bifrost_approvals_pending 0\n",
    }) |line| if (std.mem.indexOf(u8, page, line) == null) {
        std.debug.print("no {s} in\n{s}", .{ line, page });
        return error.TestUnexpectedResult;
    };
    try testing.expect(std.mem.indexOf(u8, page, "made.up") == null);

    try testing.expectEqual(@as(u16, 200), app.handle(arena, .{ .method = .GET, .path = App.health_path }).status);
    w.store.migrations = 7;
    try testing.expectEqual(@as(u16, 503), app.handle(arena, .{ .method = .GET, .path = App.health_path }).status);
}

test "shutdown: the worker stops during a job's outside call; the job and its queue run after the restart" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const arena = w.arena_state.allocator();
    const app = w.app();
    try testing.expectEqual(@as(u16, 202), w.send("/op/pay_job", "{\"id\":\"a\"}", "1"));
    try testing.expectEqual(@as(u16, 202), w.send("/op/pay_job", "{\"id\":\"b\"}", "2"));

    // More often than a job may be started: an orderly stop does not count.
    for (0..App.max_job_starts + 1) |_| {
        w.store.stopping.store(false, .release);
        var worker = try testing.io.concurrent(runWorker, .{ testing.io, testing.allocator, &app });
        try w.svc.entered.wait(testing.io);
        try testing.expectError(error.Canceled, worker.cancel(testing.io));
        const jobs = try store_mod.listJobs(&w.store, arena, false, 10);
        try testing.expectEqual(@as(usize, 2), jobs.len);
        for (jobs) |j| {
            try testing.expect(!jobEnded(j.status));
            try testing.expectEqual(@as(u32, 0), j.starts);
        }
    }
    try testing.expectEqualStrings(outside_test.unpaid, try w.invoice("a"));

    // An event stream of a waiting job ends too, instead of holding the server.
    const Sink = struct {
        pub fn send(_: @This(), _: []const u8) !void {}
    };
    try app.streamJob(testing.allocator, (try store_mod.listJobs(&w.store, arena, true, 1))[0].id, Sink{});

    w.store.stopping.store(false, .release);
    w.svc.answer = .{ .permits = 10 };
    try testing.expectEqual(@as(usize, 2), try app.runJobs(testing.allocator));
    for ([_][]const u8{ "a", "b" }) |id| try testing.expectEqualStrings(outside_test.paid, try w.invoice(id));
}

test "shutdown: a call cut short outside answers a retryable 503, applies nothing, and its retry runs" {
    var w = try outside_test.World.init();
    defer w.deinit();
    var call = try w.start("pay", "{\"id\":\"a\"}", "1");
    try w.svc.entered.wait(testing.io);
    try testing.expectEqual(@as(u16, 503), call.cancel(testing.io));
    try testing.expectEqualStrings(outside_test.unpaid, try w.invoice("a"));
    w.store.stopping.store(false, .release);
    w.svc.answer = .{ .permits = 10 };
    try testing.expectEqual(@as(u16, 200), w.send("/op/pay", "{\"id\":\"a\"}", "1"));
    try testing.expectEqualStrings(outside_test.paid, try w.invoice("a"));
}

test "jobs: one that never survives its runs is given up and the next one runs; one that was done is not" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const arena = w.arena_state.allocator();
    const app = w.app();
    w.svc.answer = .{ .permits = 10 };
    try testing.expectEqual(@as(u16, 202), w.send("/op/pay_job", "{\"id\":\"a\"}", "1"));
    try testing.expectEqual(@as(u16, 202), w.send("/op/read_job", "{\"id\":\"c\"}", ""));
    var trace: [App.trace_len]u8 = undefined;
    // The process dies during the run: the job stays `running`.
    const id = for (0..App.max_job_starts) |_| {
        const id = (try app.claimJob(arena, app.newTraceId(&trace))).?;
        try testing.expectEqualStrings("pay_job", (try store_mod.loadJob(&w.store, arena, id)).?.op);
    } else (try store_mod.nextJob(&w.store, arena)).?.id;
    try testing.expectEqual(@as(usize, 2), try app.runJobs(testing.allocator));
    try testing.expectEqual(@as(usize, 0), w.svc.calls.load(.monotonic));
    var j = (try store_mod.loadJob(&w.store, arena, id)).?;
    try testing.expectEqualStrings("failed", j.status);
    try testing.expect(std.mem.indexOf(u8, j.response.?, "\"code\":\"job_abandoned\"") != null);
    for (try store_mod.listJobs(&w.store, arena, false, 10)) |other| if (!std.mem.eql(u8, other.id, id))
        try testing.expectEqualStrings("succeeded", other.status);

    // It paid each time and died before the job was marked.
    try testing.expectEqual(@as(u16, 202), w.send("/op/pay_job", "{\"id\":\"b\"}", "2"));
    _ = try app.runJobs(testing.allocator);
    j = (try store_mod.jobFor(&w.store, arena, "pay_job", "2")).?;
    j.status = "running";
    j.starts = App.max_job_starts;
    try store_mod.saveJob(&w.store, j);
    _ = try app.runJobs(testing.allocator);
    try testing.expectEqualStrings("succeeded", (try store_mod.loadJob(&w.store, arena, j.id)).?.status);
    try testing.expectEqual(@as(usize, 1), w.svc.calls.load(.monotonic));
}

test "approvals: the server runs what a shell approved; a passing failure can be approved again with the same key" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer state.deinit();
    const arena = state.allocator();
    var dir: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const file = try std.fmt.allocPrintSentinel(arena, "{s}/a.sqlite", .{dir[0..try tmp.dir.realPath(testing.io, &dir)]}, 0);

    const gated = [_]Route{
        .{ .name = "pay", .call = struct {
            fn pay(c: *const Call) Outcome {
                return outside_test.payOr(c) catch {
                    var p = Problem.framework(500, "internal", "External call failed");
                    p.retryable = true;
                    return .{ .err = p };
                };
            }
        }.pay, .idempotency_key_required = true, .gated_effects = &.{.money} },
    };
    var served = try Store.open(file);
    defer served.close();
    for ([_][]const u8{ "a", "b" }) |id| try served.put("invoice", id, outside_test.unpaid);
    var svc: outside_test.Service = .{};
    const server: App = .{ .io = testing.io, .routes = &gated, .store = &served, .externals = .{ .ctx = &svc, .call = outside_test.Service.call } };
    var beside = try Store.open(file);
    defer beside.close();
    // The shell's own service must not be called while a server runs.
    const shell: App = .{ .io = testing.io, .routes = &gated, .store = &beside, .externals = null, .hold_lock = true };

    const H = struct {
        fn ask(app: *const App, a: std.mem.Allocator, body: []const u8, key: []const u8) ![]const u8 {
            const res = app.handle(a, .{ .method = .POST, .path = "/op/pay", .body = body, .idempotency_key = key });
            const v = try std.json.parseFromSliceLeaky(std.json.Value, a, res.body, .{});
            return v.object.get("approval").?.string["/_agent/approvals/".len..];
        }
        fn approve(app: *const App, a: std.mem.Allocator, id: []const u8) anyerror![]const u8 {
            return app.decideBeside(a, id, true, null);
        }
        fn has(doc: []const u8, part: []const u8) !void {
            if (std.mem.indexOf(u8, doc, part) == null) {
                std.debug.print("no {s} in {s}\n", .{ part, doc });
                return error.TestUnexpectedResult;
            }
        }
    };

    var lock: ?ServerLock = (try ServerLock.take(testing.io, arena, &served)).?;
    defer if (lock) |l| l.release(testing.io);
    try testing.expect(try ServerLock.take(testing.io, arena, &beside) == null);
    var runner = try testing.io.concurrent(runApprovals, .{ testing.io, testing.allocator, &server });
    defer runner.cancel(testing.io) catch {};

    // The service is down: the approval stays pending, and says so to the shell only.
    const id = try H.ask(&server, arena, "{\"id\":\"a\"}", "1");
    svc.fail = true;
    var shell_arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer shell_arena.deinit();
    var call = try testing.io.concurrent(H.approve, .{ &shell, shell_arena.allocator(), id });
    try svc.entered.wait(testing.io);
    // Meanwhile it reads as pending and cannot be approved twice.
    const during = (try server.approval(arena, id)).?;
    try H.has(during, "\"status\":\"pending\"");
    try testing.expect(std.mem.indexOf(u8, during, "decided_at") == null);
    try testing.expectError(error.ApprovalNotPending, server.decide(arena, id, true, null));
    svc.answer.post(testing.io);
    const failed = try call.await(testing.io);
    try H.has(failed, "\"status\":\"pending\"");
    try testing.expect(std.mem.indexOf(u8, failed, "decided_at") == null and std.mem.indexOf(u8, failed, "\"response\"") == null);
    try H.has((try shell.approvalFailure(arena, id)).?, "\"retryable\":true");
    try testing.expectEqualStrings(id, try H.ask(&server, arena, "{\"id\":\"a\"}", "1"));

    svc.fail = false;
    call = try testing.io.concurrent(H.approve, .{ &shell, shell_arena.allocator(), id });
    try svc.entered.wait(testing.io);
    svc.answer.post(testing.io);
    const paid = try call.await(testing.io);
    try H.has(paid, "\"status\":\"approved\"");
    try H.has(paid, "\"decided_at\"");
    try testing.expect(try shell.approvalFailure(arena, id) == null);

    // The server stops during the call: the yes stands, and the next server runs it.
    const second = try H.ask(&server, arena, "{\"id\":\"b\"}", "2");
    call = try testing.io.concurrent(H.approve, .{ &shell, shell_arena.allocator(), second });
    try svc.entered.wait(testing.io);
    try testing.expectError(error.Canceled, runner.cancel(testing.io));
    lock.?.release(testing.io);
    lock = null;
    try testing.expectEqualStrings("approving", (try store_mod.loadApproval(&served, arena, second)).?.status);
    lock = (try ServerLock.take(testing.io, arena, &served)) orelse blk: {
        try testing.io.sleep(.fromMilliseconds(20), .awake); // the shell looked just then
        break :blk (try ServerLock.take(testing.io, arena, &served)).?;
    };
    served.stopping.store(false, .release);
    svc.answer.post(testing.io);
    try testing.expectEqual(@as(usize, 1), try server.runApproved(testing.allocator));
    try H.has(try call.await(testing.io), "\"status\":\"approved\"");

    // It dies during the call: back to a human.
    var a = (try store_mod.loadApproval(&served, arena, second)).?;
    a.status = "running";
    try store_mod.saveApproval(&served, a);
    try testing.expectEqual(@as(usize, 0), try server.settleCutApprovals(testing.allocator)); // its writes were applied
    try H.has((try server.approval(arena, second)).?, "\"status\":\"approved\"");
    try served.db.run("DELETE FROM idempotency WHERE idem_key = '2'", .{});
    try store_mod.saveApproval(&served, a);
    try testing.expectEqual(@as(usize, 1), try server.settleCutApprovals(testing.allocator));
    try testing.expectEqualStrings("pending", (try store_mod.loadApproval(&served, arena, second)).?.status);
    try H.has((try shell.approvalFailure(arena, second)).?, "died during the call");
}

test "outside calls: a commit cut short or refused outside can be sent again with its key; the service sees one key" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var store = try Store.open(":memory:");
    defer store.close();
    try store.put("invoice", "a", outside_test.unpaid);
    var svc: outside_test.Service = .{ .fail = true };
    const app: App = .{ .io = testing.io, .routes = &outside_test.routes, .store = &store, .externals = .{ .ctx = &svc, .call = outside_test.Service.call } };
    const planned = app.handle(arena, .{ .method = .POST, .path = "/op/pay", .query = "mode=plan", .body = "{\"id\":\"a\"}", .idempotency_key = "1" });
    const token = (try std.json.parseFromSliceLeaky(std.json.Value, arena, planned.body, .{})).object.get("plan").?.object.get("commit_token").?.string;
    const commit: Request = .{ .method = .POST, .path = "/op/pay/commit", .body = try std.fmt.allocPrint(arena, "{{\"commit_token\":\"{s}\"}}", .{token}), .idempotency_key = "1" };

    svc.answer.post(testing.io);
    try testing.expectEqual(@as(u16, 500), app.handle(arena, commit).status);
    svc.fail = false;
    svc.answer.post(testing.io);
    const done = app.handle(arena, commit);
    try testing.expectEqual(@as(u16, 200), done.status);
    try testing.expect(!done.replayed);
    const again = app.handle(arena, commit);
    try testing.expectEqual(@as(u16, 200), again.status);
    try testing.expect(again.replayed);
    try testing.expectEqual(@as(usize, 2), svc.calls.load(.monotonic));
    var other = commit;
    other.idempotency_key = "2";
    try testing.expectEqual(@as(u16, 410), app.handle(arena, other).status);
}

test "durable writes: on for calls, off for traces and feeds, and an app can turn them off" {
    var store = try Store.open(":memory:");
    defer store.close();
    const level = struct {
        fn f(s: *Store) !i64 {
            var st = try s.db.prepare("PRAGMA synchronous");
            defer st.deinit();
            _ = try st.step();
            return st.int(0);
        }
    }.f;
    try testing.expectEqual(@as(i64, 2), try level(&store));
    const fd: Feed = .{ .io = testing.io, .gpa = testing.allocator, .store = &store };
    var b = try fd.batch();
    try testing.expectEqual(@as(i64, 1), try level(&store));
    b.deinit();
    try testing.expectEqual(@as(i64, 2), try level(&store));
    try store.saveTrace("tr_1", "", "{}", "{}");
    try testing.expectEqual(@as(i64, 2), try level(&store));
    store.durable = false;
    store.sync(true);
    try testing.expectEqual(@as(i64, 1), try level(&store));
}

const reader_test = struct {
    fn look(c: *const Call) Outcome {
        const body = c.tx.get("item", "1") catch return .{ .err = Problem.framework(500, "internal", "read") };
        return .{ .ok = .{ .data = body orelse "null" } };
    }
    fn all(c: *const Call) Outcome {
        const rows = c.tx.list("item", 100) catch return .{ .err = Problem.framework(500, "internal", "list") };
        return .{ .ok = .{ .data = std.fmt.allocPrint(c.arena, "{d}", .{rows.len}) catch "0" } };
    }
    fn price(c: *const Call) Outcome {
        c.tx.store.markMemory("price");
        const body = c.tx.get("price", "1") catch return .{ .err = Problem.framework(500, "internal", "read") };
        return .{ .ok = .{ .data = body orelse "null" } };
    }
    /// Says it only reads, and writes.
    fn sly(c: *const Call) Outcome {
        c.tx.insert("item", "2", "{\"n\":2}") catch return .{ .err = Problem.framework(500, "internal", "write") };
        return .{ .ok = .{ .data = "true" } };
    }
    const routes = [_]Route{
        .{ .name = "look", .call = look, .reads_only = true },
        .{ .name = "all", .call = all, .reads_only = true, .job = true, .idempotency_key_required = true },
        .{ .name = "priced", .call = look, .reads_only = true, .cost = 3 },
        .{ .name = "price", .call = price, .reads_only = true },
        .{ .name = "sly", .call = sly, .reads_only = true },
    };

    fn call(app: *const App, arena: std.mem.Allocator, op: []const u8, key: ?[]const u8) Response {
        return app.handle(arena, .{ .method = .POST, .path = std.fmt.allocPrint(arena, "/op/{s}", .{op}) catch unreachable, .body = "{}", .idempotency_key = key });
    }
};

test "readers: a read needs no lock, sees every write before it, and falls back to the store" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir: [std.fs.max_path_bytes]u8 = undefined;
    const file = try std.fmt.allocPrintSentinel(arena, "{s}/a.sqlite", .{dir[0..try tmp.dir.realPath(testing.io, &dir)]}, 0);
    var store = try Store.open(file);
    defer store.close();
    const H = reader_test;
    var app: App = .{ .io = testing.io, .routes = &H.routes, .store = &store, .trace = .errors, .cost_budget = .{ .units = 5, .window_ns = std.time.ns_per_hour } };
    try store.put("item", "1", "{\"n\":1}");
    try store.openReaders(testing.allocator, 2);
    // Learns the store's tables once.
    try testing.expectEqual(@as(u16, 200), H.call(&app, arena, "look", null).status);

    {
        // Someone holds the store, with a write not committed yet.
        store.mutex.lockUncancelable(testing.io);
        defer store.mutex.unlock(testing.io);
        try store.begin();
        try store.put("item", "1", "{\"n\":7}");
        const r = H.call(&app, arena, "look", null);
        try testing.expect(std.mem.indexOf(u8, r.body, "{\"n\":1}") != null);
        try store.commit();
        try testing.expect(std.mem.indexOf(u8, H.call(&app, arena, "look", null).body, "{\"n\":7}") != null);
    }

    // What a reader cannot do runs on the store, once.
    try testing.expectEqual(@as(u16, 200), H.call(&app, arena, "sly", null).status);
    try testing.expect(try store.version("item", "2") > 0);
    try testing.expect(std.mem.indexOf(u8, H.call(&app, arena, "price", null).body, "null") != null);
    try store.put("price", "1", "{\"p\":4}");
    try testing.expect(store.isMemory("price"));
    for (0..3) |_| try testing.expect(std.mem.indexOf(u8, H.call(&app, arena, "price", null).body, "{\"p\":4}") != null);

    // A budget is spent once per call; a job's answer is stored under its key.
    try testing.expectEqual(@as(u16, 200), H.call(&app, arena, "priced", null).status);
    try testing.expectEqual(@as(u16, 429), H.call(&app, arena, "priced", null).status);
    try testing.expectEqual(@as(u16, 202), H.call(&app, arena, "all", "k").status);
    _ = try app.runJobs(testing.allocator);
    const done = H.call(&app, arena, "all", "k");
    try testing.expectEqual(@as(u16, 200), done.status);
    try testing.expect(std.mem.indexOf(u8, done.body, "\"data\":2") != null);
    try testing.expectEqual(@as(?*claims_mod.Holder, null), store.claims.first);
    try testing.expectEqual(@as(usize, 2), store.readers.free_len);

    // A call that read more than `max_replay` keeps its trace, without a replay record.
    app.trace = .all;
    for ([_]usize{ 7, 6 }, [_]bool{ true, false }) |max, kept| {
        app.max_replay = max;
        const r = H.call(&app, arena, "look", null);
        const id = (try std.json.parseFromSliceLeaky(std.json.Value, arena, r.body, .{})).object.get("trace").?.string;
        try testing.expect(try app.traceDoc(arena, id, .contract) != null);
        try testing.expectEqual(kept, try app.traceDoc(arena, id, .replay) != null);
    }
}

test "outside calls: a server's death leaves the records to the call that used them, until it is sent again or time is up" {
    var w = try outside_test.World.init();
    defer w.deinit();
    const arena = w.arena_state.allocator();
    const app = w.app();
    // Outside when the server dies: its claims are on disk.
    var cut = try w.start("pay", "{\"id\":\"a\"}", "1");
    try w.svc.entered.wait(testing.io);
    const row = (try w.store.db.prepare("SELECT items FROM held"));
    try testing.expect(try row.step());
    const items = (try row.text(arena, 0)).?;
    row.deinit();
    try testing.expectEqualStrings("[{\"table\":\"invoice\",\"id\":\"a\"}]", items);
    w.svc.answer.post(testing.io);
    try testing.expectEqual(@as(u16, 200), cut.await(testing.io));
    try testing.expectEqual(@as(usize, 0), try w.store.loadHeld(arena, 1)); // forgotten when it ended

    // The next server, after a death during a payment of `b`.
    try w.store.saveHeld(arena, "pay", "2", &.{.{ .table = "invoice", .id = "b" }}, app.nowNs());
    try testing.expectEqual(@as(usize, 1), try w.store.loadHeld(arena, app.nowNs() + std.time.ns_per_hour));
    const other = app.handle(arena, .{ .method = .POST, .path = "/op/pay", .body = "{\"id\":\"b\"}", .idempotency_key = "3" });
    try testing.expectEqual(@as(u16, 503), other.status);
    try testing.expect(std.mem.indexOf(u8, other.body, "records_in_doubt") != null);
    try testing.expectEqual(@as(u16, 503), w.send("/op/touch", "{\"id\":\"b\"}", "4"));
    try testing.expectEqual(@as(u16, 200), w.send("/op/read", "{\"id\":\"b\"}", "5"));
    try testing.expectEqual(@as(u16, 200), w.send("/op/touch", "{\"id\":\"c\"}", "6"));
    // A job that needs them waits its turn instead of failing.
    try testing.expectEqual(@as(u16, 202), w.send("/op/pay_job", "{\"id\":\"b\"}", "7"));
    _ = try app.runJobs(testing.allocator);
    try testing.expectEqual(@as(u16, 202), w.send("/op/pay_job", "{\"id\":\"b\"}", "7"));
    // Sent again, the call finishes; then the job learns that the invoice is paid.
    w.svc.answer.post(testing.io);
    try testing.expectEqual(@as(u16, 200), w.send("/op/pay", "{\"id\":\"b\"}", "2"));
    try testing.expectEqual(@as(usize, 2), w.svc.calls.load(.monotonic));
    try testing.expectEqual(@as(usize, 0), try w.store.loadHeld(arena, 1));
    _ = try app.runJobs(testing.allocator);
    try testing.expectEqual(@as(u16, 409), w.send("/op/pay_job", "{\"id\":\"b\"}", "7"));

    // Nobody sent it again: its time is up.
    try w.store.saveHeld(arena, "pay", "8", &.{.{ .table = "invoice", .id = "c" }}, app.nowNs());
    _ = try w.store.loadHeld(arena, app.nowNs() - 1);
    try testing.expectEqual(@as(u16, 200), w.send("/op/touch", "{\"id\":\"c\"}", "9"));

    // A shell beside the server sees what the server's calls hold.
    try testing.expectEqual(@as(?*claims_mod.Holder, null), w.store.claims.first);
    var shell = app;
    shell.hold_lock = true;
    try testing.expectEqual(@as(u16, 503), shell.handle(arena, .{ .method = .POST, .path = "/op/pay", .body = "{\"id\":\"c\"}", .idempotency_key = "10" }).status);
    try testing.expectEqual(@as(?*claims_mod.Holder, null), w.store.claims.first);
    try testing.expectEqual(@as(usize, 2), w.svc.calls.load(.monotonic));
}
