# Feeds: apps that relay a live outside source

Status: implemented in 0.8.0 (milestones "Feeds", "Live topics", "Quiet reads" and
"examples/quotes" in `AGENTS.md`); `examples/quotes` is the worked example. Where the
code differs from the design below, section 0 says so, and `docs/DECISIONS.md` has the
reasons. galdr builds on the same host pieces (galdr `docs/feeds.md`).

## 0. As built

- Tasks are declared with `bf.task("source", feeds.source.run, .{ .restart = .{...},
  .data = &cfg })`; `Task.data(Config)` reads `data` back. Besides `io`, `arena`,
  `turn`, `sleep`, `stopping` and `now`, a task has `connect(host, port, timeout)` and
  `within(timeout, function, args)`, because Zig 0.17's threaded `Io` has no connect or
  read timeout: a source behind a partition would otherwise hang the task.
- A batch is a value, not a callback: `var b = try t.feed.batch(); defer b.deinit();
  try b.put(...); try b.publish(...); try b.commit();`. It holds the store lock until
  `deinit`, so no read (`feed.read`, `feed.list`) inside its scope.
- `live.Options.commands` is a list: `&.{ .{ .name = "subscribe", .op =
  "stream.subscribe" } }`. Error replies are `{"type":"error","code":...,"error":...}`.
  A frame over `max_message` closes with 1009. Missed pongs do not drop a client yet.
- Per-op `.trace` overrides `ServeOptions.trace`; `.writes` keeps calls to ops that
  require an Idempotency-Key, and every failure.
- Signals are installed with `sigaction`, not through `Io`; norn scenarios stop a
  server by `Shutdown.request`.
- `bf.config.load(T, io, arena, env, path, "PREFIX")` takes the environment map
  (`init.environ_map`); a missing file gives `T`'s defaults.
- In `examples/quotes` the fake source is a separate TCP process (`quotes source`)
  rather than a task, so the source task is the one a real deployment would run, and a
  dropped source is detected by `stale_ms` without ticks. The norn scenario is
  `sim/norn/quotes.zig`: a cut-down relay, a partition of the source marks the quote
  stale, a heal makes it fresh again with later ticks.

## 1. Why

The motivating app is septar (MieluNegru/septar, Rust): it keeps a connection to IBKR
TWS / IB Gateway, holds the latest quote of each configured ticker, and serves them
read-only on the LAN over REST, a WebSocket stream and MQTT. A spike on bifrost 0.7.0
(2026-12-16) served septar's REST routes unchanged in shape from three `.read` ops
(`GET /health`, `/api/v1/quotes`, `/api/v1/quotes/{symbol}`, a bare JSON array, `null`
for unset fields, 404 with `"error": "unknown symbol: XYZ"`), with a fake feed writing
every 250 ms while 2000 concurrent GETs all answered 200. What it had to work around:

| Gap | In the spike |
| --- | --- |
| No place for app-owned long-running work | `main` copied `bf.serve` to own the `Store` and start the feed with `io.concurrent` |
| No supported write path outside an op | `Store.begin` / `version` / `apply` / `commit` under `store.mutex` by hand; `Write`'s kind type is not exported |
| The live channel is broadcast-only and ignores client frames | A client that asked for SPY got AAPL; no subscribe/unsubscribe, snapshot, per-client throttle, connection limit or close code |
| Every GET stores a trace (~2 KB) | 2000 GETs grew the database by ~4 MB (capped at 10 000 traces) |
| Unknown paths answer the agent 404, where `error` is an object | Breaks `{"error": "..."}` for REST-only clients |
| No SIGINT/SIGTERM handling | No way to unsubscribe, disconnect or close sockets with 1001 on shutdown |

Everything below keeps the ground rules: handlers never touch I/O, time and randomness
come from `Io`, contracts are comptime.

## 2. App tasks (`ServeOptions.tasks`)

```zig
return bf.run(init, ops.all, .{
    .tasks = &.{ .{ .name = "ibkr", .run = feeds.ibkr.run, .restart = .{ .min_ms = 1000, .max_ms = 60_000 } } },
    ...
});

// feeds/ibkr.zig: may use std.Io.net; is not an op file.
pub fn run(t: *bf.Task) !void {
    while (true) {
        try t.feed.put(m.Quote, "aapl", quote);   // one record
        try t.sleep(.fromMilliseconds(250));      // cancelable
    }
}
```

- `host.Task`: `{ name, run: *const fn (*host.TaskCtx) anyerror!void, restart }`. The
  transport starts every task in its group once it listens (both transports, and the
  job worker's group), restarts one that returns an error after a backoff (logged at
  `warn` with the task name), and cancels all of them on shutdown (section 6).
- `TaskCtx` (`bf.Task` in the framework): `io`, `gpa`, an arena reset per loop turn
  (`t.turn()`), `feed` (section 3), `sleep` and `now` from `Io`, so a task runs on
  `host.Sim` and norn like the transport does.
- Task code lives outside `ops/` (convention `feeds/`). `bifrost check` keeps rule
  handler-io for `ops/` and adds **feed-in-ops**: an op file imports a task module.
- `bf.serve` keeps its signature; `host.serve` takes the same `tasks`.

## 3. Feed writes (`host.Feed`)

- `feed.put(T, id, value)` inserts or replaces, `feed.delete(T, id)`, and
  `feed.batch(fn)` runs several in one SQLite transaction under `Store.mutex` (a task
  that coalesces ticks writes once per window, not once per tick).
- No idempotency row and no trace per write: a feed is not a call. Records still get a
  new version, so a plan that read a quote goes `plan_stale` when it changes, and a read
  op's trace still records exactly what it read, so replay is unchanged.
- `feed.publish(topic, key, message)` (section 4) is queued and sent after the batch
  commits, as `ctx.notify` is after a call.
- **Memory tables.** `pub const durability = .memory;` on a record type stores it in an
  attached in-memory SQLite database (`ATTACH ':memory:' AS mem`): same `ctx.read` /
  `ctx.list` / `ctx.find`, no disk writes, empty after a restart. Quotes are memory
  records; config-derived ticker rows can be either.
- Testing: `Harness.feed()` returns a `Feed` on the harness store and manual clock, so
  tests write as the task would and then call routes.

## 4. Live topics

The live channel today greets, counts and forwards `ctx.notify` to a subject's sockets
or to all. septar's stream needs per-connection selection. Additions to
`live.Options`, all optional, so the current behaviour is the default:

| Member | Meaning |
| --- | --- |
| `commands` | Ops a client may run by sending `{"op": "<command>", ...}` text frames, e.g. `.{ .subscribe = "quotes.subscribe", .unsubscribe = "quotes.unsubscribe" }`. The rest of the frame is the op's input (unknown members rejected as usual). |
| `on_connect` | An op run on connect with the query string as input (`?symbols=AAPL,SPY`). |
| `throttle_ms` | Per connection and key, at most one message per window; the newest wins, a slow client skips values instead of queueing them. 0: no coalescing. |
| `max_connections` | Further upgrades answer 503 problem+json (`live_full`). |
| `max_message` | Largest client frame; larger closes with 1009. |

- Ops bound as commands are declared `.live = true` (rule **live-op-read-only**: effect
  `.read` only) and see the connection: `ctx.subscribe(topic)`, `ctx.unsubscribe(topic)`,
  `ctx.topics()`, and `ctx.reply(message)` (sent to this connection only, in order,
  before anything published later). They are not routes, MCP tools or `/op` calls, and
  their traces are kept only under `trace = .all` (section 5).
- `ctx.publish(topic, key, message)` and `feed.publish` go to every connection
  subscribed to `topic`; `key` is what throttling merges on (a ticker name). `null`
  topic: every connection (status messages).
- A command that fails replies `{"type":"error","error":"<detail>"}`; a frame that is not
  JSON or names no known command gets the same with `code` `invalid_command`.
- On shutdown each connection is closed with 1001 (going away). The server already
  pings every `ping_ns`; a connection that missed the previous pong is dropped.
- septar's protocol maps as: `status` = `publish(null, ...)`; `subscriptions` and
  `snapshot` = `ctx.reply` from the subscribe op; `quote` = `feed.publish("quote:" ++
  name, name, ...)`; staleness flips come from the task republishing.

## 5. Quiet reads and REST-only errors

- `ServeOptions.trace`: `.all` (default, the agent contract), `.writes` (calls with any
  effect but `.read`, and every failure) or `.errors`. Per op, `.trace` overrides it.
  An untraced call still answers `X-Trace-Id`; `GET /_agent/trace/{id}` answers 404
  `trace_not_kept`. A deviation from contract section "traces": `docs/DECISIONS.md`.
- `ServeOptions.not_found = .rest`: paths outside `/op`, `/mcp` and discovery that no
  route binds answer 404 problem+json with a string `error` (as route errors already
  do), instead of the agent envelope. `/op/...` keeps the agent 404.

## 6. Shutdown

`bf.run` installs SIGINT/SIGTERM handlers (through `Io`, so norn can deliver them):
stop accepting, cancel tasks (each gets `shutdown_grace_ns`, default 5 s, to unsubscribe
and disconnect: cancellation reaches it at its next `sleep` or socket read), close live
connections with 1001, finish in-flight requests, close the store, exit 0.
`ServeOptions.on_shutdown` is not needed: a task's `defer` is where cleanup goes.

## 7. Configuration helper

`bf.config.load(T, io, gpa, path, "SEPTAR")` reads a ZON or JSON file into `T` and applies
environment overrides `SEPTAR_SECTION__KEY=value` (comma lists for slices), with errors
that name the key. TOML is out of scope (no std parser); an app that must keep a TOML
file brings its own parser.

## 8. `examples/quotes`

A septar-shaped app with a fake source: a task that emits deterministic ticks from the
seed for configured tickers, goes "disconnected" on a schedule, and a second task that
publishes to a fake sink (standing in for MQTT). Ops `server.health`, `tickers.list`,
`quotes.list`, `quote.get` with septar's paths, the live stream at `/api/v1/ws` with
subscribe/unsubscribe/snapshot/throttle, `trace = .writes`, `not_found = .rest`.
Checked by Harness tests, `tests/quotes.hurl`, `tests/quotes_live.py` on both
transports, and a norn scenario: a partition of the source marks quotes stale and
publishes `status`, recovery resubscribes.

## 9. The IBKR client itself

Not part of bifrost; it is what a septar port would write as a task. IBKR ships no C
client. The official TWS API has C++, Java, C# and Python clients, under IBKR's API
licence (not redistributable in this repo); its C++ client needs Intel's decimal
floating-point library, and recent versions encode messages with protobuf. Choices:

1. **A native Zig client** of the socket protocol subset septar uses (handshake and
   server-version negotiation, `reqMarketDataType`, `reqContractDetails`, `reqMktData`,
   tick price/size/string/option-computation, errors, `nextValidId`), as a separate
   package, the way the Rust `ibapi` crate is native. Testable on `host.Sim` by
   replaying recorded byte streams. Recommended.
2. **The official C++ client behind a C shim**, compiled by `zig c++`: least protocol
   work, but the licence, the decimal library and protobuf come with it.
3. **IBKR's Client Portal Web API** (HTTPS + WebSocket market data through the Client
   Portal Gateway): only `std.http` and a WebSocket client, but the gateway needs a
   browser login and re-authentication, which suits a LAN appliance poorly.
