# AGENTS.md: bifrost

You are building bifrost, an agent-native web framework for **Zig 0.17**. Read
`docs/agent-contract.md` before changing anything that touches HTTP behaviour. The
contract repo's Hurl suite is the acceptance test.

## Architecture

```
src/root.zig        public API: op(), Ctx, serve(), Effect, Idempotency
src/schema.zig      comptime JSON Schema generation from Zig types
src/contract.zig    op descriptors, OpenAPI, MCP tools, agent card, llms.txt (generated)
src/host/mcp.zig    MCP JSON-RPC over Streamable HTTP; tools/call runs through App.run
src/host/root.zig   bifrost_host: App.handle (routing, envelope, plan/commit, idempotency, approvals, jobs)
src/host/rest.zig   REST bindings: rules, route matching, input assembly, REST responses, OpenAPI
src/host/live.zig   the live channel: WebSocket hub, presence, notices after commit
src/host/store.zig  SQLite records, Tx (reads, writes, derived ids), plans, idempotency rows
src/host/query.zig  filters, order, cursors and indexes behind Tx.select and Ctx.query
src/host/flush.zig  group commit: one fsync of the log for every call that waits
src/host/lock.zig   which process serves a database: a lock file beside it
src/host/metrics.zig Prometheus metrics (`ServeOptions.metrics`)
src/host/migrate.zig migrations: changing stored records once, before the server starts
src/host/claims.zig what calls hold while an outside service answers and the lock is free
src/host/sqlite.zig hand-declared SQLite binding (amalgamation compiled by build.zig)
src/host/http.zig   host.Transport on http.zig; the only file that imports httpz
src/host/io_http.zig host.IoTransport on std.Io.net + std.http.Server (runs under norn)
src/host/sim.zig    host.Sim: simulated std.Io (no files/network, seeded entropy, manual clock)
src/testing.zig     bf.testing.Harness: call/commit/replay ops and traces on host.Sim
src/cli/            the `bifrost` CLI: check, test, new op, contract diff (std only)
examples/invoicing  reference app from agent-contract/reference-app/invoicing.md
examples/garden     a shared garden: a whole app with its web page (docs/garden.md)
examples/economy    a game's economy with fehu-economy's API (docs/economy.md)
examples/quotes     a septar-shaped quote relay: app tasks, memory records, live topics
src/host/feed.zig   app tasks (supervised, restarted, stopped on shutdown) and feed writes
sim/norn            separate package: a bifrost server and clients in a norn world
```

`bifrost_host` must not import `bifrost`; galdr depends on it alone.

## Ground rules

1. **Zig 0.17 only.** All I/O takes an `std.Io` parameter. Never call blocking APIs that
   bypass `Io`. Never use `std.time.timestamp()` or a global PRNG: time and randomness
   come from `Io` so simulation stays deterministic.
2. **Handlers never touch I/O.** They receive `*Ctx` and use `ctx.read`, `ctx.list`, `ctx.query`,
   `ctx.insert`, `ctx.update`, `ctx.delete`, `ctx.external` and `ctx.money` (outside
   services, implemented outside `ops/`). A handler file that imports `std.net`, `std.fs` or
   `std.http` is a bug. `bifrost check` must flag it.
3. **Comptime does the contract.** Schemas, descriptors and routing tables are computed at
   comptime from the op declaration. No runtime reflection, no hand-written JSON.
4. **Contract violations are compile errors** with a message that names the rule, e.g.
   `bifrost: op "invoice.create" declares effect .write but idempotency = .none (rule
   idempotency-required)`.
5. **One arena per request.** Handlers allocate from `ctx.arena`; nothing outlives the
   request except what goes through the store.
6. Keep public API names stable once M3 ships; changes go in `docs/DECISIONS.md`.

## The loop

| Command | Does |
| --- | --- |
| `just check` | `zig build` + `zig fmt --check` + `bifrost check` (op-file rules). |
| `just check-json` | `bifrost check --json`: one diagnostic per line, `{"file","line","col","rule","message","fix"}`. |
| `just test` | Unit tests for both modules, the CLI and the example. |
| `just test-sim` | `bifrost test --json --sim --seeds 8`: the suite on 8 simulation seeds. |
| `just test-json` | `bifrost test --json`: `fail` lines, then a `summary` line. |
| `just drift` | Regenerates `examples/invoicing/AGENTS.md`; fails if it changed. |
| `just contract-diff` | `bifrost contract diff` against `examples/invoicing/contract.json`. |
| `just example` | Runs the invoicing reference app on :8080. |
| `just conformance` | Runs the agent-contract Hurl suite against the example (`just conformance std_io` on the std.Io transport), then `tests/rest.hurl`. |
| `just garden` | `examples/garden` on :8787 and `tests/garden_live.py` (`just garden std_io`). |
| `just economy` | `examples/economy` on :8788 and `tests/economy.py`: rules, races, answers equal to fehu's, kills (`just economy std_io`). |
| `just quotes` | `examples/quotes` with its fake source: `tests/quotes.hurl`, `tests/quotes_live.py`, SIGTERM (`just quotes std_io`). |
| `just rest` | `tests/rest.hurl` (the example's REST routes) on a fresh server (`just rest std_io`). |
| `just test-norn` | `sim/norn`: a bifrost server and its clients under norn, through partitions and swarm faults. |
| `just crash` | `tests/crash.py`: kills a server around its outside calls, once per way a call can run (`just crash std_io`). |
| `just access` | `tests/access.py`: who can call, read and subscribe to what, on both transports (`docs/deployment.md`). |
| `just upgrade` | `tests/upgrade.py`: databases written by released versions, and a backup and restore (`just upgrade std_io`). |
| `python3 tests/smoke.py BIN TRANSPORT` | A few calls, a kill and a restart; CI runs it on Windows. |
| `just walkthrough` | `tests/walkthrough.py`: the README's "Getting started" in a fresh app, its contract snapshot and its generated guide. |
| `just doctor` | Installed tools against the versions CI uses. |
| `just bench` | `bench/`: latency of reads and writes at a fixed rate, with and without slow outside calls (`docs/bench.md`). |
| `just bench-compare BASE NEW` | Two builds of `bench/` by turns, also with slower flushes (`--sync-ms`). |
| `just power-loss` | `tests/power_loss.py`: cuts the power of a server under writes and looks for every answered one. |
| `just bench-matrix` | The target workload of `docs/bench.md` with 100,000 records, lock and CPU use, and the highest rates (about 8 minutes). |

Run `just check && just test` after every change. Never declare a milestone done with
either failing.

## Milestones

- [x] **M0: it builds.** The skeleton builds and its 6 tests pass on Zig 0.17.1
      (checked 2026-12-15). `examples/invoicing` exits with `error.NotImplemented` from
      `host.serve`, which is expected until M1. When changing Zig versions, record it in
      `docs/DECISIONS.md` and bump `minimum_zig_version` and the CI pin together.
- [x] **M1: transport.** http.zig master (pinned commit, Zig 0.17) behind
      `host.Transport`. `POST /op/{name}` decodes input with unknown-field rejection
      and returns the envelope; routing and the envelope live in transport-neutral
      `host.App.handle`, which the tests drive without a socket (checked 2026-12-15).
- [x] **M2: errors.** Zig error sets become problem+json with `code` = snake_case of the
      error name, `type` = `urn:op:{name}:{code}`, the declaration's `.next` hints and
      `.paths` pointers. `invalid_input` carries the JSON Pointer of the first bad member;
      428 `idempotency_key_required` is enforced. Rules next-unknown-error,
      path-unknown-field and next-unknown-op are compile errors (checked 2026-12-15).
- [x] **M3: store, idempotency, plan/commit.** SQLite 3.49.2 (official amalgamation,
      hand-declared binding), versioned JSON records, typed `ctx.read/list/insert/update/
      delete`, `?mode=plan` with effects + commit token, `/op/{name}/commit` with 409
      `plan_stale` / 410 `plan_expired`, ids derived from the idempotency key, replay with
      `Idempotent-Replayed: true` and 422 `idempotency_key_reused` (checked 2026-12-15).
- [x] **M4: discovery.** `/_agent/ops[/{name}]`, `/openapi.json` (3.1), `/llms.txt`,
      `/.well-known/agent-card.json` and `/mcp` (Streamable HTTP: initialize, ping,
      tools/list, tools/call; Origin checked; GET 405), all generated from the
      declarations; MCP verified with the official Python SDK (checked 2026-12-15).
      Rule mcp-reserved-field.
- [x] **M5: author tooling.** `bifrost check --json` (compiler rule errors located at
      the op declaration, `zig fmt`, lints handler-io and one-op-per-file),
      `bifrost test --json`, `bifrost new op <name>` (op file, plan-mode test, replay
      fixture run by `Harness.replay`), `bifrost contract diff` (`.breaking` text or
      `--allow-removal` acknowledges), generated app `AGENTS.md` via
      `<app> agents-md --write` (checked 2026-12-15).
- [x] **M6: traces and simulation.** Every op call (HTTP and MCP) records a trace
      served at `/_agent/trace/{id}`; `host.replay` / `Harness.replayTrace` rerun it on
      exactly what it read and compare decisions, and the example replays three traces
      recorded from a running server. Tests run on `host.Sim`, a simulated `Io`;
      `bifrost test --sim` sweeps seeds (checked 2026-12-15). norn was unreachable, so
      Sim stands in for it and covers `App.handle`, not the socket transport.
- [x] **M7: untrusted text.** `bf.Untrusted([]const u8)` type serialised as
      `{"untrusted": …}` with `x-untrusted` in the schema. Full suite passes; tag v0.1.0.
      Done: `bf.Untrusted(T)` / `bf.untrusted(text)` (output-only, rule
      untrusted-in-input), schema and MCP `outputSchema` carry `x-untrusted`, llms.txt
      tells callers to treat such values as data; the example's customer names use it
      (checked 2026-12-15). Tagged v0.1.0 on 2026-12-15.
- [x] **Conformance.** `just conformance` passes all 9 files of the agent-contract suite
      (github.com/aoprisan/agents-web-framework v0.1.0, pinned by commit in the justfile; CI
      job `conformance`), checked 2026-12-16. The 202 approval gate (contract 2.2), which
      the suite does not exercise, is covered by the example's tests and
      `<app> approvals`. Tagged v0.1.1 on 2026-12-16.
- [x] **Jobs.** Contract 2.1: `.job = true` ops answer 202 `job_started` with a
      `/_agent/jobs/{id}` URL (JSON, or server-sent events with
      `Accept: text/event-stream`). The transport's worker runs them; retries with the
      key return the job, then its response. Commits and approvals start jobs too.
      `Harness.runJobs` / `Harness.job`; `<app> jobs [list [--all] | cancel ID]`.
      `ctx.progress(done, total, message)` fills the running job's `progress`, served
      from `Store.running` so polls and event streams no longer wait for the run.
      Checked 2026-12-16 by tests, end to end on a server, and `02-jobs.hurl`.
- [x] **Cost budgets.** `.cost = N` ops report `cost: {units, remaining}`;
      `ServeOptions.cost_budget` limits each caller per window, answering 429
      `budget_exceeded` with `retry_after`; `contract diff` flags a new or higher cost.
      The caller is the peer IP unless `ServeOptions.caller_of` decides (`host.callers`:
      `peer`, `header(name)`, `credential`, `forwardedFor(trusted)`).
      `Harness.cost_budget` / `.caller` for tests. Checked 2026-12-16 by tests and end
      to end on a server, and `03-cost.hurl` (contract v0.3.0).
- [x] **Outside services.** `bf.external` declares a service, `ctx.external` calls it
      (`.external` effect): live through `ServeOptions.externals = bf.externals(...)` with
      a retry-stable key, `planned` in plan mode, recorded responses on replay. A plan
      with outside calls commits by running the call live. `Harness.stub` for tests.
      Checked 2026-12-16 by host and framework tests.
- [x] **Contract v0.2.0.** The pin moves to agent-contract v0.2.0: `just conformance`
      passes all 10 files (94 requests), `02-jobs.hurl` included; traces use outcome
      `job_started`. Tagged v0.2.0 on 2026-12-16.
- [x] **Contract v0.3.0.** The reference app's `invoice.delete` (always gated:
      `ServeOptions.auto_approve_except`), `invoice.export` (`.cost = 10` under a 30-unit
      budget) and `invoice.send` (outside service `mail.send`, a fake). `just conformance`
      passes all 13 files (126 requests), checked 2026-12-16. Tagged v0.3.0 on
      2026-12-16.
- [x] **v0.4.0.** `ServeOptions.caller_of` (who a caller is for cost budgets, with
      `host.callers`) and job progress (`ctx.progress`, served from `Store.running`).
      Version 0.4.0 (checked 2026-12-16).
- [x] **v0.4.1.** README with a getting-started walkthrough run on a new app;
      `bifrost test` passes `-Dsim-seed` only with `--sim`, and a fresh database
      logs no upgrade-column errors. Version 0.4.1 (checked 2026-12-16).

- [x] **Money.** `ctx.money(E, request)` / `Tx.money` move money through an outside
      service: the `external` path (plan pretends, replay reuses, commit runs live,
      retry-stable key), listed as a `money` effect and recorded with `"money": true`.
      Ops declare `.money`, so the approval gate holds the call first. Checked
      2026-12-16 by host and framework tests.
- [x] **v0.5.0.** `ctx.money` / `Tx.money`, and the v0.4.1 work (v0.4.1 was not
      tagged). Version 0.5.0 (checked 2026-12-16).
- [x] **norn.** `host.IoTransport` (`ServeOptions.transport = .std_io`,
      `<app> serve --transport std_io`): HTTP/1.1 on `std.Io.net` and `std.http.Server`,
      a task per kept-alive connection, server-sent events, the job worker in the same
      group. The conformance suite passes 13/13 on it. `sim/norn` (norn v0.1.0, pinned by
      commit) runs an unchanged `main` calling `bf.run` on it with three clients through
      partitions and swarm faults: exactly-once orders, stable ids across retries, one
      trace hash per seed. Checked 2026-12-16.

- [x] **REST routes (v0.6.0).** `.http` on an op binds a plain HTTP route
      (`host.Route.http`, `src/host/rest.zig`): input from path, query and body, REST
      answers (status, `Location`, `Link`, problem+json with per-error statuses), the
      same runAs pipeline. Rules `http-*` at comptime, OpenAPI path items, contract
      snapshot `route` and diff, `Harness.request`, `bifrost new op --http`. Example
      routes and `tests/rest.hurl` (`just rest`, and in `just conformance`) pass on
      both transports with the contract suite still 13/13 (checked 2026-12-16).

- [x] **App backends (v0.7.0).** Bearer credentials (`ctx.issueCredential`,
      `.auth`), request context (`.context`, `ctx.request`, `ctx.lastSeen`), CORS,
      the live channel (`ServeOptions.live`, `ctx.notify`), `bf.Json` / `bf.Maybe`,
      body modes and per-route limits, `ctx.fail`, `ctx.find`, `ctx.randomCode`,
      admin ops (`bf.runWith`, `<app> call`). `examples/garden` replicates the Garden
      game's Rust server (`docs/garden-port.md`); `just garden` and
      `tests/garden_live.py` pass on both transports, the contract suite still 13/13
      (checked 2026-12-16). Tagged v0.7.0 on 2026-12-16 (with the REST routes;
      v0.6.0 was not tagged).

Feeds: apps that relay a live outside source, such as septar (IBKR quotes on the LAN).
Design and the spike that motivated it: `docs/feeds.md`.

- [x] **Feeds (v0.8.0).** `ServeOptions.tasks` (`host.Task`, `bf.Task`): app tasks
      started by both transports, restarted with backoff, canceled on shutdown, outside
      `ops/` (rule feed-in-ops). `host.Feed` writes (`put`, `delete`, `batch`) under the
      store lock with no idempotency row or trace; `durability = .memory` records;
      `Harness.feed()`. SIGINT/SIGTERM shutdown in `bf.run` (tasks get
      `shutdown_grace_ns`). `bf.config.load` (ZON/JSON + `PREFIX_SECTION__KEY`).
      `Task.connect` / `Task.within` (timeouts the threaded `Io` lacks). Checked
      2026-12-16 by host and framework tests and `just quotes` on both transports.
- [x] **Live topics (v0.8.0).** `live.Options.commands`, `on_connect`, `throttle_ms`
      (newest per key wins), `max_connections` (503 `live_full`), `max_message`;
      `.live = true` ops (rule live-op-read-only) with `ctx.subscribe`/`unsubscribe`/
      `topics`/`reply`; `ctx.publish` / `feed.publish` by topic; close 1001 on shutdown.
      The current broadcast behaviour stays the default. Checked 2026-12-16 by host
      tests, `examples/quotes` tests and `tests/quotes_live.py` on both transports.
- [x] **Quiet reads (v0.8.0).** `ServeOptions.trace` (`.all` default, `.writes`,
      `.errors`) and per-op `.trace`, 404 `trace_not_kept`; `ServeOptions.not_found =
      .rest` (string `error` on unbound paths). Deviations in `docs/DECISIONS.md`.
      Checked 2026-12-16 by tests and `tests/quotes.hurl`.
- [x] **examples/quotes.** A septar-shaped app on a fake source and a fake sink:
      septar's REST paths and `/api/v1/ws` protocol, Harness tests, `tests/quotes.hurl`,
      `tests/quotes_live.py` on both transports, a norn scenario where a source
      partition marks quotes stale. The contract suite still 13/13. Checked 2026-12-16
      (`just quotes`, in `just conformance`; `sim/norn/quotes.zig` in `just test-norn`).
      Version 0.8.0.
- [x] **v0.8.1.** A 404 `unknown_op` no longer suggests live-channel commands
      (aoprisan/bifrost#25). Version 0.8.1 (checked 2026-12-16).

- [x] **Who reads what, and for how long.** Traces, jobs and approvals of a call made
      with a credential are its subject's only (404 for others). Calls are forgotten
      `ServeOptions.retry_window_ns` (30 days) after they ended (`Store.prune`, run by
      `host.runWorker` on both transports). Checked 2026-12-22 by host tests with two
      identities and an anonymous caller, and by opening a v0.9.0 database.

- [x] **Queries and indexes.** `ctx.query` (filters, ranges, `bf.given`, order by a
      member, cursors) and `pub const indexes` on record types, built by the worker as
      SQLite expression indexes; `ServeOptions.indexes` for galdr. Rules `query-*`.
      Checked 2026-12-22 by a randomized comparison with a model (with and without
      indexes, on disk and in memory), query plans, replays, and the examples on both
      transports.

- [x] **Outside calls without the lock.** A live call releases the store lock while a
      service answers and holds claims (`src/host/claims.zig`) meanwhile; its handler runs
      again with the answer. `App.hold_lock` keeps the lock (the CLI). Checked 2026-12-22
      by concurrency tests (one charge per invoice, waiting retries, deadlock, budget),
      `just bench`, the contract suite and `just test-norn`.

- [x] **Migrations.** `bf.migration` / `ServeOptions.migrations` (`src/host/migrate.zig`),
      `<app> migrate [--dry-run]`, rule migration-memory (`docs/migrations.md`). Checked
      2026-12-22 by host and framework tests, and by a second version of an app taking
      over the database of a running first one.

- [x] **Operations.** `ServeOptions.metrics` (`src/host/metrics.zig`), `/_agent/health`,
      `docs/deployment.md`. Checked 2026-12-22 by host tests and, on both transports, by
      stopping a server during an outside call, killing it during a job, backing it up under
      writes, restoring, and running a static build in an empty root.

- [x] **v0.10.0.** The work above since 0.9.0, listed in `CHANGELOG.md`; `just walkthrough`,
      `just doctor`, `docs/compatibility.md`, and a database of this version for
      `just upgrade`. Reads beside other calls, records in doubt after a crash, Windows.
      Version 0.10.0 (checked 2026-12-22).

- [x] **A shared garden.** `examples/garden` is an app of its own with a web page
      (`docs/garden.md`); the port of the Garden game's server ended with v0.10.0. Sites can
      be served at `/`. Checked 2026-12-23 by its tests, `just garden` on both transports, and
      two people in a browser, one with a lost answer.

- [x] **v0.11.0.** Compiled SQL statements are kept, two passes fewer over big bodies
      (`docs/bench.md`), sites at `/`, the shared garden; a database of this version for
      `just upgrade`. Version 0.11.0 (checked 2026-12-23).

- [x] **v0.11.1.** A token that could not be checked is a 500 to retry, not a 401, and the
      check waits for the write lock. Version 0.11.1 (checked 2026-12-23).

- [x] **Writes together, and work at a time.** One flush of the log for
      the calls that wait at the same moment (`src/host/flush.zig`), and scheduled
      ops (`.every_ms`, `host.Route.every_ns`). Checked 2026-12-23 by `just bench-compare`,
      `just power-loss` on both transports, and host and framework tests.

- [x] **An economy.** `examples/economy` (`docs/economy.md`) serves fehu-economy's API. Checked
      2026-12-23 by its tests and `just economy` on both transports, which gives the answers of
      the Rust server.

- [x] **v0.12.0.** Writes that share a flush, scheduled ops, MCP 2026-07-28, the economy; a
      database of this version for `just upgrade`. Version 0.12.0 (checked 2026-12-23).

## Definition of done

`just check`, `just test` and `just conformance` pass; before a release, record its database for
`just upgrade` (`docs/deployment.md`, Upgrade); new public API has a doc comment
written for an agent reader; `docs/DECISIONS.md` notes any deviation from the contract.

- [x] **Embedded sites (v0.9.0).** Optional `ServeOptions.site` serves public files
      and scoped SPA navigation after API routing. `just ledger` builds the Elm
      invoicing example on port 18127. See `tests/ledger.hurl` and `src/host/site.zig`.
