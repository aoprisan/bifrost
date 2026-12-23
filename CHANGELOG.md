# Changelog

Why things are as they are: [docs/DECISIONS.md](docs/DECISIONS.md). What stays the same between
versions: [docs/compatibility.md](docs/compatibility.md).

## 0.12.0 (2026-12-23)

Nothing to change in an app, and no database change. Two things behave differently: a read may show
another call's write up to one flush before it is on the disk (`group_commit = false` turns that
off), and `/mcp` refuses a protocol version it does not know instead of ignoring the header.

- `/mcp` also speaks MCP 2026-07-28, which has no handshake: `server/discover`, a version in every
  request, checked `Mcp-Method` and `Mcp-Name` headers. Older clients work as before.
- `examples/economy`: a game's economy with the API of fehu-economy, and `just economy`, which
  checks that both give the same answers ([docs/economy.md](docs/economy.md)).
- Scheduled ops: with `.every_ms = 1000` the server calls an op itself once in each interval, for
  work that is due at a time (`host.Route.every_ns` for galdr, `Harness.runSchedules` in tests).
- Writes at the same time share one wait for the disk (`ServeOptions.group_commit`, on): about twice
  as many writes per second as 0.11.0 with 32 connections, 9 times on a disk that takes 2 ms
  ([docs/bench.md](docs/bench.md)). A call is still answered only when its writes are on the disk,
  but others can see them up to one flush earlier.
- Requests with a credential no longer write at each call; `ctx.lastSeen` is exact to the second.
- `just power-loss` cuts the power of a server under writes and looks for every answered one;
  `just bench-compare` measures two builds by turns.

## 0.11.1 (2026-12-23)

Upgrade from 0.10.0 or 0.11.0 if callers sign in with tokens. No API or database change.

**Fixed**

- Now and then a call with a good token was answered 401, on a database file with readers (since
  0.10.0). A token the server fails to check is now a 500 with `retryable` true.

## 0.11.0 (2026-12-23)

Nothing to do before upgrading: no API, contract or database change.

- `ServeOptions.site` can be served at the root: `.prefix = "/"`. Ops and the server's own
  paths come first.
- `examples/garden` is no longer a port of a game's server but an app of its own, with a web
  page: a shared garden ([docs/garden.md](docs/garden.md)). The port is in v0.10.0.
- Less work per call: compiled SQL statements are kept per connection, a body with a caller or
  request context is no longer parsed an extra time, and an uploaded file is written into the
  input once. Writes at full load gain 16 to 24% ([docs/bench.md](docs/bench.md)).

## 0.10.0 (2026-12-22)

**Look at these before upgrading**

- Traces, jobs and approvals of a call made with a credential answer 404 to everyone but the
  same subject. A client that read them without its token must send it.
- Finished calls are forgotten after 30 days (`retry_window_ns`); their keys then make new calls.
- A handler that calls an outside service can run several times before its call ends. It must
  depend on nothing but `ctx` and its input.
- Calls are flushed to disk before they are answered. `durable_writes = false` is faster, and a
  power loss can then undo the last answers.
- Handlers of ops that only read can run at the same moment. They must depend on nothing but
  `ctx` and their input. `readers = 0` gives the old order back.
- `/_agent/trace/{id}/replay` is 404 for a call that read more than 1 MiB (`max_replay`).
- Only one server can use a database. A second one refuses to start.
- An op's own error named `InvalidCursor` now gets the framework's 400 `invalid_input`.

**New**

- `ctx.query` with filters, order and cursors; `pub const indexes` on record types.
- Migrations: `bf.migration`, `ServeOptions.migrations`, `<app> migrate [--dry-run]`.
- Prometheus metrics (`ServeOptions.metrics`) and `GET /_agent/health`.
- Other requests go on while an outside service answers; calls on the same records wait.
- Ops that only read run beside other calls (`readers`).
- After a crash during an outside call, the records it used wait for its retry: others get a
  503 `records_in_doubt` for up to 10 minutes (`in_doubt_ns`).
- Windows (x86_64, gnu ABI), tested in CI.
- `<app> approvals approve` hands the call to the running server.
- Guides: [deployment](docs/deployment.md), [migrations](docs/migrations.md),
  [compatibility](docs/compatibility.md).

**Fixed**

- Jobs, commits and approvals cut off by a crash end properly after a restart. A job during
  which the process dies three times fails with `job_abandoned`.
- A server told to stop during a job's outside call exits.
- Four ways past the access limits: a token in a retried registration's trace, that trace being
  public, commit tokens working for other subjects, and live connections outliving a revoked
  credential.

**Measured limits** ([bench.md](docs/bench.md): 4 virtual processors, 100,000 records)

- At 500 requests per second with 10% writes: p99 at most 7 ms, and 20 ms while a job reads
  the whole table.
- At most: about 4,500 mixed requests per second, 10,000 with `.trace = .writes`, 2,000 writes.
- An op that writes and reads a whole table still stops the others for about 0.1 s per 100,000
  records.

**Known risks**

- A call that was outside when the server died and is not sent again within 10 minutes no
  longer keeps others from its records. The service may have acted.
- Exactly one effect at an outside service needs a service that honours the key it is sent.
- `<app> call` holds the database during an outside call.
- There is no way back from a migration except a backup.
- Neither a power loss nor a disk fault is simulated in the tests.
