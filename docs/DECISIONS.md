# Decisions

Record every deviation from `docs/agent-contract.md` and every toolchain or API choice
here, newest first, one short entry each: date, decision, why.

- 2026-12-23: `/mcp` serves MCP 2026-07-28 beside the versions with a handshake. That revision
  removed `initialize`, sessions and `ping`, so a client that speaks nothing older could not use a
  bifrost app at all.
  - One endpoint, as the specification allows: a request that names its version in `params._meta`
    is of the new era, everything else of the old. The contract's section 2.3 (2025-11-25, an
    `Mcp-Session-Id` from `initialize`) holds as before.
  - Headers are compared with the body, and a request where they differ is refused (`-32020`): a
    gateway may have allowed the call by its header. An unknown version, also one named in the
    header alone, gets `-32022` with the list of versions; such a header used to be ignored.
  - `tools/list` may be kept for 5 minutes by anybody (`cacheScope` `public`). It is the same for
    every caller and changes only when another build starts.
  - Not offered: the tasks extension (jobs have their own documents, contract 2.1),
    `subscriptions/listen` (tools do not change while a server runs) and `x-mcp-header`.
- 2026-12-23: Scheduled ops: `.every_ms` (`host.Route.every_ns`), called by the server itself.
  - Work that is due at a time had no good place. A task's `Feed` writes are no call: not flushed to
    disk, not repeatable by key, not replayable, and what they read may have changed when they
    write. A client polling an op depends on that client.
  - A tick is an ordinary live call, in the store lock, with the key
    `schedule:{op}:{start of the interval in ms}`. So ids and outside keys are stable, an
    interval's changes are made once, and a trace of it replays.
  - A tick that changed nothing stores nothing, not even its key: calling it again is harmless, and
    a second-by-second look for work would otherwise leave 86,400 rows a day.
  - Missed intervals are skipped, not made up for. An op finds what is due by time, so one call
    does it, and a server that was down for a day does not start with a day of calls.
  - Closed to clients, because `{}` from anybody would be a way to run it early, and because there
    is no caller to authenticate. `money` and `irreversible` are refused: nobody is there to approve.
  - One after another, in declaration order. An op that waits long for an outside service delays
    the others; put that work in a job.
- 2026-12-23: Calls at the same time share one wait for the disk (`ServeOptions.group_commit`).
  - A call used to hold the store lock while its commit was flushed, so writes per second were at
    most one per flush. Now it commits without a flush (`synchronous = NORMAL`, which leaves the
    commit in the write-ahead log), lets go of the lock, and waits until one `fsync` of the log
    has covered its commit. Whoever comes first makes that `fsync` for everyone committed so far
    (`flush.zig`).
  - The promise is the same: no call is answered before its writes are on the disk, and neither
    is a retry that repeats an answer. New is what others see: a read or a live notice may show
    a write up to one flush before it is on the disk. After a power loss that write may be gone,
    and its caller never had an answer.
  - Commits that nobody waits for with the lock free still flush by themselves: calls that went
    outside, plans' commits, jobs, approvals.
  - A flush that fails cannot be tried again: the kernel may have dropped the pages and report
    success the next time. From then on writes answer 500 and `/_agent/health` 503 until the
    server is started again and SQLite has read the log.
  - `just power-loss` checks it: a library under the server keeps a copy of what was flushed,
    the server is killed under writes, and every answered write must be in the copy.
- 2026-12-23: An index that another process dropped shows at a kept statement's first step instead
  of when it is prepared; `Store.select` handles both.
- 2026-12-23: A credential is looked up on a reader, and `last seen` is written at most once a
  second per subject. It was a write under the lock for every request with a token, reads too.
- 2026-12-23: A token that could not be checked answers 500 `internal`, `retryable` true. It answered
  401 as if none had been sent, and a client that believes a 401 throws a good token away.
  - The check failed now and then since 0.10.0: it wrote (when the caller was last seen) with its
    read still open, and then SQLite does not wait for the write lock but fails at once. A reader
    connection takes that lock for a moment when it catches a commit half way. The read is now over
    first, and the writes are one transaction. A write outside `begin` must not have a read open.
- 2026-12-23: Each connection keeps the SQL statements it has compiled, up to 128; the one unused
  longest goes first. Compiling them for every call was over half the work of a small one.
  - `Stmt.deinit` resets the statement and clears its values instead of finalizing it, so it holds
    no read lock and no copy of a record. SQLite compiles it again by itself when the schema changed.
  - Whether a body names a reserved member (`_caller`, `_request`) is found by looking for its
    characters; only a body that may is parsed for it. The op's decoding refuses what is not JSON.
- 2026-12-23: `examples/garden` is an app of its own instead of a port of the Garden game's server.
  - The port proved that bifrost could take over an existing API. It had done that, and an example
    that copies another product's routes, words and rules teaches little about designing one.
  - The shared garden has other records, rules, routes and tests, and a page, which the port left to
    the game. Entries below that name `docs/garden-port.md` or the port's ops mean v0.10.0.
  - Not in it: outside services (`examples/invoicing` has one) and calls from other origins, which
    host tests and `tests/access.py` cover; the page is served from the same address.
- 2026-12-23: A site can be mounted at `/`. An app with one page wants it at its address, and
  redirecting from `/` was not possible either. Paths under `/op`, `/_agent`, `/mcp` and the other
  reserved ones never fall back to the page, so a mistyped one still answers 404 in JSON.
- 2026-12-22: After a crash, the records of a call that was outside wait for its retry.
  - Before a call goes outside, its claims are written to the table `held`, on disk before the
    service is asked, and deleted in the transaction that ends the call. The next server gives
    them to orphans (`claims.zig`). The call sent again with its key adopts them, however it runs:
    live, as a job, a commit or an approval.
  - A call that would change such a record, or go outside on its account, gets 503
    `records_in_doubt` with `retry_after` instead of waiting: nobody knows when, or whether, the
    retry comes. A job goes back to the queue. Reads go on.
  - After `ServeOptions.in_doubt_ns` (10 minutes from the start) others may go ahead. For ever
    would let one client that gave up block a record; the app can read what became of the
    charge at the service in that time.
  - A budget is not kept: over-counting one is not worth refusing calls for.
  - Costs one more flush to disk per round of outside calls, small beside the call itself.
  - Shell commands that call outside without a server read the same table.
- 2026-12-22: Ops that only read run beside other calls.
  - An op whose declared effects are all `.read` runs on one of `ServeOptions.readers` (4)
    connections of its own, without the store lock. In WAL mode it sees every commit before it
    began. Its handler can therefore run at the same moment as another's: handlers were
    already told to depend on nothing but `ctx` and their input.
  - It falls back to the store when it needs what only the store has: records in memory
    (`durability = .memory`), a table not known yet, a write (which such an op may not make).
    Calls with a key or a cost, and jobs, first claim those under the lock.
  - Databases in memory have no readers, so tests and the simulation take the old path; the
    new one is covered by a test on a file, the suites and the benchmark.
  - `host.Route.reads_only` is false by default, for hosts whose handlers cannot run at once.
- 2026-12-22: A call that read more than `ServeOptions.max_replay` (1 MiB) has no replay record:
  `/_agent/trace/{id}/replay` answers 404 and says why. Saving one of 19 MB stalled everyone for
  0.2 to 0.4 s. The trace itself stays whole, as contract section 9 asks.
- 2026-12-22: Windows (x86_64, gnu ABI) is built and tested in CI: the unit tests, and
  `tests/smoke.py` on both transports. It needed no change. The msvc ABI is not supported: Zig
  ships no libc headers for SQLite there. The other scripts under `tests/` were not tried on it,
  and norn does not build for it.
- 2026-12-22: What limits the server (`docs/bench.md`, `just bench-matrix`): the store lock.
  - Done: a call's trace is written out after it lets go of the lock, and saved in one commit.
    The caller still finds it as soon as it has its answer.
  - What this entry first proposed, a limit on replay records and reads without the lock, is
    done: see the next entries up.
- 2026-12-22: Who can do what, tried with two users and an anonymous caller (`just access`).
  Four ways past the documented limits are closed:
  - The trace of a retried registration held the token. Every valid credential in an answer or
    input is now replaced, found by its hash, not only those the call itself issued. A replay of
    a call whose input held one runs with `<credential>` instead.
  - The trace of an anonymous registration was public, and its input and key were enough to
    get the stored answer, token included (without a key the trace id is the key). It now
    belongs to the credential's subject. Contract section 9 wants every trace id to resolve:
    this one does for the caller, who has the credential.
  - A commit token worked for whoever had it: for a read or a job it gave the planner's data.
    Another subject now gets 410 `plan_expired`, as for an unknown token.
  - Live connections outlived the credential they were opened with. Revoking closes them with
    1008, also for one that was still opening.
- 2026-12-22: What a crash or a power loss leaves behind (`just crash`, `tests/crash.py`).
  - A commit sent again with its key is answered like a live call's retry (contract section
    6): the stored response, or its approval, or, when the server died or the service failed
    during the outside call, the call runs with the same key for the service. It was 410 "already
    committed", also when nothing had been applied: the caller could only plan again, and
    with a new key charge twice. A used token with another key is still 410.
  - An approval whose call was applied before the process died is `approved` at the next
    start, not `pending`. An approved job starts in one transaction with its approval's end.
  - `busy_timeout` is set before the journal mode: a server restarted after a crash while a
    shell command had the database open could fail with "database is locked".
  - Calls commit with `synchronous = FULL`. With `NORMAL` a power loss could undo a payment
    that its client had an answer for, so nobody would send it again. Traces, budgets, "last
    seen" and feeds stay at `NORMAL`; `ServeOptions.durable_writes = false` puts calls there
    too. The wait for the disk happens under the store lock.
  - Then unsolved, and solved in an entry above: after a crash another call could use the
    records before the retry came.
- 2026-12-22: The server runs the calls approved in a shell.
  - `<app> approvals approve` ran the call itself and held the database while a service
    answered: with a 7 s service the server's writes froze and failed after 5 s. It could not
    see which records the server's calls had claimed either, so one invoice could be charged
    by both. Now the command stores the human's yes, a task in the server runs the call with
    claims like any other, and the command waits (`App.decideBeside`). Callers see `pending`
    until the call has ended.
  - Whether a server runs is told by a lock on `<database>-server` (`src/host/lock.zig`),
    which the system releases when a process dies. It also keeps a second server out.
  - An approved call that fails for a passing reason leaves its approval `pending`. It became
    `approved` with a failed response, so the only way on was a new request with a new key,
    which could charge a second time if the service had acted before failing.
  - A call during which the server died goes back to a human instead of running again by
    itself: it may be what killed the server. After an orderly stop the next server runs it.

- 2026-12-22: Stopping with a job running, and jobs that kill the server.
  - A server told to stop during a job's outside call never exited. `std.Io` delivers a
    cancelation once, the call took it for a failure of the service, and the worker went on.
    Now whoever takes it sets `Store.stopping`: the worker, event streams and `std_io`
    connections end, waiting jobs stay queued, and the job that was cut short stays `running`
    for the next server instead of failing.
  - A live call cut short answers 503 `shutting_down`, retryable, without asking the handler,
    which would have taken it for an answer from the service. It was 500 before.
  - A job is given up after three runs during which the process died (`App.max_job_starts`,
    column `jobs.starts`), with the framework error `job_abandoned`. It used to run at every
    start and block the queue. Three, because systemd's default gives up after five starts.
    A job whose writes were applied is never given up: only its answer is missing.
  - Neither code is in the agent contract.

- 2026-12-22: Operating a server (`docs/deployment.md`).
  - `ServeOptions.metrics` serves Prometheus text (`src/host/metrics.zig`). Off by default,
    with an optional token, because it tells who reads it which ops are used. Labels take
    only values the app declares: an unknown op name in a request creates no series.
  - `GET /_agent/health` is always served. It begins a transaction, so it also fails after
    another version migrated the database. It is not in the agent contract.
  - http.zig runs 256 request threads instead of its default 32. A call occupies one while
    a service answers: with 40 such calls the health check took 1.1 s, with 200 it took
    8.5 s, and now neither delays it. 256 threads used about 41 MB in that test.

- 2026-12-22: Migrations (`src/host/migrate.zig`, `docs/migrations.md`).
  - A migration maps one record to one record (or none) and sees nothing else, so it can
    be tested as a function and works the same in galdr. Changes across tables are admin
    ops.
  - All pending ones run in one transaction before the server starts. A failure undoes
    them all and the server does not start, so the previous version can go on.
  - The database keeps the names it had. A version that does not know the newest refuses
    to start, and a process that was running when another migrated gets no more
    transactions (`Store.begin` compares a count): otherwise it would write old records
    among the new. This costs one small query per call.
  - Uncommitted plans expire (410 `plan_expired`), including those a queued job was to
    commit, because they hold records in the old shape. Queued live calls and pending
    approvals keep only their input and run on the new version. Trace replays use the
    records as they were, so a trace from before a migration may no longer replay.
  - There is no migration back: restore a backup.

- 2026-12-22: A live call releases the store lock while an outside service answers.
  Measured first (`docs/bench.md`): with one outside call of a second always under way, the
  median read took 3.5 s instead of 1 ms. Now it takes 1.2 ms.
  - The handler is stopped at the call, its transaction rolled back, and it runs again
    from the start with the answer. It may run several times, so it must depend on
    nothing but `ctx` and its input, which replay already asked of it. The clock, the ids,
    issued tokens and random bytes are the same in each run, and the service is called
    once. After 64 rounds the lock is kept, so a handler that asks something else each
    time still ends.
  - Releasing the lock alone would let two payments of one invoice both read "unpaid" and
    both charge. So the call claims (`src/host/claims.zig`) the records it read and wrote,
    its key and its caller's cost budget until it ends. Another call waits before writing
    one of them, or before going outside having read one; reads never wait. `list`, `find`
    and `query` claim their whole table, because a new record could change their result:
    prefer `ctx.read` by id in ops that call services.
  - Two calls that each need what the other holds would wait forever. One then answers a
    retryable 500 with nothing applied; a retry sends the service the same key.
  - Claims live in the server's memory. `<app> approvals approve` and `<app> call` are
    another process, so they keep the lock (`App.hold_lock`), and the server's writes wait
    for the database as before. The reverse is not covered: they do not see what a call on
    the server has claimed. Feed writes (`host.Feed`) do not wait either; a call whose
    record a feed changed meanwhile decides again on the new value.
  - A waiting call and one that is outside each occupy a transport thread or task.
- 2026-12-22: `ctx.query` filters, orders and pages records, and `pub const indexes` on a
  record type makes it fast. Records stay JSON in one table, so an index is a partial
  SQLite index on `json_extract` of its members. Without statistics SQLite often prefers
  the primary key to such an index, so bifrost chooses the index and names it in the SQL
  (`INDEXED BY`); if another process dropped it, the query scans. With 100,000 records a
  filtered, ordered page of 10 took 194 ms by scan and 0.15 ms by index (debug build).
  - The worker builds an index the first time the record type is used, under the store
    lock (about half a second for 100,000 records), and drops ones the type no longer
    declares. Until then queries scan and answer the same.
  - Cursors hold the last id and order member, not a position, so records added or
    removed between pages never shift the rest. Text sorts by bytes, not by a language's
    rules. Integers above 2^63 compare as floating point.
  - The read is recorded with one record past the page, so a replay also knows whether a
    next page exists. Like `list`, a query is not re-checked at commit (only reads by id
    make a plan stale); the doc comment of `ctx.find` claimed otherwise and is corrected.
  - `error.InvalidCursor` joins `FrameworkError`: 400 `invalid_input` at `/cursor`. An op
    that already declared an error of that name now gets this answer for it.
  - In the example `invoice.list`, `next_cursor` is no longer the last invoice's id but
    opaque text; a cursor handed out by an older version answers that 400.
  - The garden example's `market.list` and `swaps.list` promised newest and oldest first
    but went by id, which is a hash; they now order by time.

- 2026-12-22: Calls are forgotten 30 days after they ended (`ServeOptions.retry_window_ns`;
  0 keeps them forever, as before). Only traces used to be pruned, so the database grew
  with every write. Stored answers, finished jobs and decided or expired approvals go
  together, because each is what a retry with the key is answered from. Plans go a day
  after they expired, budget windows once they are over and a day old. Queued and running
  jobs, the plans they apply and pending approvals always stay. **A key sent again after
  the window makes a new call**, so a client must not retry later than that; the contract
  sets no limit. The worker prunes at start and every 10 minutes, at most 500 rows per
  table under one lock. SQLite reuses the freed pages but does not shrink the file. Stored
  answers from an older version carry no time, so their 30 days start at the first prune.
- 2026-12-22: `/_agent/trace/{id}`, its `/replay`, `/_agent/jobs/{id}` and
  `/_agent/approvals/{id}` of a call made with a credential are served to the same subject
  only; anyone else gets the 404 of a document that does not exist. They hold inputs and
  the records read, and an id travels in logs, links and support tickets, so knowing one
  should not be enough for an op that asks who is calling. This covers ops with `.auth`
  `.required` or `.optional`. Calls without a credential, and ops with no `.auth`, stay
  readable by whoever has the id, as the contract describes. A sender whose credential was
  refused is nobody, so that trace stays readable by id. So do documents stored before the
  upgrade: they carry no owner. Operators read everything: `App.traceDoc`, `App.job`,
  `App.approval`, the CLI, and `Harness.trace` / `.replayRecord` / `.job`.
- 2026-12-22: `sim/norn` pins norn by its tag `v0.2.0` and kills the server. SQLite's
  I/O is invisible to norn, so the test keeps an in-memory `Store` across the crash and
  `Store.afterCrash` (new) does what reopening the file after a kill does: rolls back an
  open transaction, empties memory tables, forgets locks and running jobs. It does not
  model a power loss. One kill is aimed at a commit whose answer is still in flight,
  with the clients cut off; random kills almost never hit that window, and without it
  the test passed even when the idempotency rows were deleted. galdr's `sim` command
  uses the same call.
- 2026-12-22: A job started by a commit finishes after a restart. A run cut short after
  its plan was marked used came back as 410 `plan_expired`, although its writes were
  applied or its outside call was made. `App.commitLocked` now finishes that run: a plan
  with outside calls runs live again (the service gets the same key, so deduplication
  is the provider's), unless its response was stored; any other plan answers with its
  data, as its writes and the mark share a transaction. A plan whose op is gated by the
  time it resumes still answers 410: it may have been sent to a human, never run.
- 2026-12-16: A 404 `unknown_op` no longer suggests live-channel commands
  (`Route.live`) in `next`: they are hidden from `/op` and MCP, so naming one sent the
  caller to an op it cannot run (`App.closeNames`; checked by a host test and
  `tests/quotes.hurl`).
- 2026-12-16: Feeds, live topics and quiet reads, version 0.8.0 (`docs/feeds.md`,
  `examples/quotes`). App tasks are declared with `bf.task(name, run, .{restart, data})`
  and supervised by the host (`src/host/feed.zig`): an error restarts the task after a
  doubling backoff, logged at `warn`. Shutdown is cooperative: `Shutdown.request`
  (SIGINT/SIGTERM through `sigaction`, so norn cannot deliver a signal; it calls
  `request` itself), then tasks get `shutdown_grace_ns` to return from `Task.sleep` with
  `error.Canceled`, then the group is canceled. Zig 0.17's threaded `Io` panics on a
  connect timeout, so `Task.connect` races the connect against a sleep (`Io.Select`),
  closing a stream that connected meanwhile, and `Task.within` does the same for any
  call (a read from a quiet source). Feed batches hold the store lock until `deinit`
  and keep a copy of their `Feed`, not a pointer. Memory tables are a second
  `records` table in `ATTACH ':memory:' AS mem`; their versions come from a counter
  that starts at the disk counter plus 2^40, so they never collide with disk versions,
  but a plan made before a restart can miss a memory change (memory records are
  rewritten after a restart anyway). `ServeOptions.trace = .writes` keeps a trace when
  the op requires an Idempotency-Key (the host's "has effects" test: every write
  requires one) or the status is 400 or more; a trace not kept answers 404
  `trace_not_kept`, a deviation from contract section "traces" that only an app
  choosing it sees. Live commands and `on_connect` run like calls (prepare, a Tx in a
  rolled-back transaction) but are not routes, MCP tools or descriptors; their
  `subscribe`, `unsubscribe` and `reply` are not recorded in traces and do nothing on
  replay. The throttle keeps the newest waiting message per connection and key and
  the hub's ticker flushes it; a client that misses pongs is not dropped yet (the ping
  stays a keep-alive). `not_found = .rest` answers unbound paths with problem+json
  that has a string `error`. httpz's `server.stop()` is called once (a second call
  writes to a closed fd).
- 2026-12-16: Backends for apps, version 0.7.0, driven by porting the Garden game's
  Rust server (`examples/garden`, `docs/garden-port.md`). Bearer credentials are
  issued by the host (`Tx.issueCredential`: 32 random bytes as hex, only the SHA-256
  kept), recorded as the call `credential.issue` and shown as `<credential>` in
  traces. The caller and the request context reach ops as the input members
  `_caller` and `_request`, which clients may not send; idempotency keys are scoped
  per subject and `_request` is left out of the input hash. Live notices are the call
  `live.notify`, sent after commit and never in plan mode or replay. Last-seen times
  are records in the host table `_seen`, so they replay (reading one makes a plan
  stale when the subject is seen again). Random codes are the recorded call
  `random.bytes`; a plan draws zeros. CORS preflights are answered before routing.
  Raw bodies arrive base64 in a string member (rule http-body-raw-string), so the
  input stays JSON. REST problems carry an `"error"` member for clients that read
  `{"error": msg}`. `Tx.find` compares with `json_extract(...) IS` so booleans and
  null match (a missing member matches null). Zig 0.17 dropped the `**` array
  operator; literals stand in. Admin ops (`bf.runWith`) replace app-specific CLI
  subcommands and are never served.
- 2026-12-16: REST bindings (`.http` on an op, `host.Route.http`, `src/host/rest.zig`),
  an extension beyond agent-contract: a plain HTTP route into an op, answering the
  output itself and `application/problem+json` instead of the envelope
  (`docs/rest-bindings.md`). The served descriptor gets no `http` member, because the
  contract's descriptor schema is closed; routes are published in OpenAPI and in the
  `<app> contract` snapshot (`route`), where `contract diff` treats a changed or
  removed route as breaking. Domain errors stay 422 unless the binding maps them
  (`.errors`). The binding rules live in `host.rest.check`, allocation-free so bifrost
  runs them at comptime and galdr at startup. Without `Content-Length` or chunked
  encoding the std.Io transport now treats a request as bodiless (it used to read a
  PUT or POST until the peer closed, and asserted on a kept-alive connection).
  Version 0.6.0.
- 2026-12-16: A second transport, `host.IoTransport` (`src/host/io_http.zig`), built
  on `std.Io.net` and `std.http.Server` only. http.zig stays the default: it runs its
  own threads and epoll loop, so norn cannot simulate it. `ServeOptions.transport`
  chooses, and `host.serve` dispatches. The new transport takes heads up to 16 KiB
  (a larger one closes the connection) and bodies up to 1 MiB (413), and it decodes
  chunked request bodies. The norn test is a separate package (`sim/norn`), so norn
  is never a dependency of bifrost's users. It uses an in-memory database: SQLite does
  its own syscalls, which norn cannot see, so a server crash or disk fault cannot be
  simulated until a SQLite VFS on `std.Io` files exists. `host.Sim` stays for op tests
  (`bf.testing.Harness`).
- 2026-12-16: Money (`ctx.money` / `Tx.money`). The contract names a `money` effect class
  but not how money moves, and an app moves it through a payments provider, so a money
  call is an outside call: same services (`bf.external`, `ServeOptions.externals`), same
  key, plan, replay and commit rules. The difference is what a reader sees: plans,
  traces and records list it as a `money` effect (`target` the service, summary `move
  money via <service>`), not `external`, and the op must declare `.money`, which puts
  it behind the approval gate. Records mark the call `"money": true` (absent for an
  ordinary call, so older records read the same); replay refuses a recorded call whose
  kind differs, as it refuses another service.
- 2026-12-16: No `bifrost new app`. The README's getting-started section gives the four
  files of a new app (`build.zig`, `build.zig.zon` via `zig fetch --save`, `main.zig`,
  `ops.zig` with the marker line). The app's build.zig installs the CLI from the
  dependency and forwards `-Dsim-seed` to it. `bifrost test` passes `-Dsim-seed` only
  with `--sim`, so an app that does not forward it still runs its tests. Found by
  building an app from the v0.4.0 tarball; the walkthrough was checked step by step.
- 2026-12-16: Job progress (contract 2.1, optional `progress`): `ctx.progress(done,
  total, message)` / `Tx.progress`. A job's run holds the store lock from start to end,
  so progress cannot go through SQLite: GETs and event streams would wait for the run.
  Running jobs are listed on `Store.running`, a fixed-size board with its own lock
  (16 jobs; id, op and trace that fit its buffers; messages cut at 256 bytes), and
  `App.job` / `App.streamJob` read a running job from it. Side effect: polling or
  streaming a running job no longer stalls until it ends. Progress is not stored, so a
  finished job's document has none, and a stream sends one `running` event per
  report. `<app> jobs list` runs in its own process on its own connection and does not
  wait either (in WAL mode a reader never waits for another connection's write
  transaction; it sees the last committed state, where the job is already `running`),
  but it cannot show progress, which lives in the server's memory.
- 2026-12-16: Who a caller is for cost budgets is the server's choice (contract 3.1), so
  it is a hook: `ServeOptions.caller_of` / `App.caller_of`, a `CallerFn` that sees the
  peer address and the request headers (`Request.headers`, filled by the transport)
  and names the budget to spend. `App.handle` resolves it once, so `/op` and `/mcp`
  agree. Null keeps the peer IP. Ready-made: `host.callers.peer`, `.header(name)`
  (only behind an authenticating gateway: clients can send any value),
  `.credential` (16 hex digits of the SHA-256 of `Authorization`, so no secret is
  stored in the `budgets` table) and `.forwardedFor(trusted)` (the rightmost
  untrusted `X-Forwarded-For` entry, and only when the peer is a trusted proxy). Their
  answers carry `ip:`/`id:`/`cred:` prefixes so an identity of one kind cannot spend
  another kind's budget; the default (no hook) stays the bare address, as before.
- 2026-12-16: bifrost v0.3.0 was first tagged on e716b97, with version strings at 0.2.0
  and the conformance pin on the contract PR head f0e0f46. Nobody had fetched it, so the
  tag moves to the commit that sets version 0.3.0 and pins the contract's v0.3.0 tag
  (3c69e5b; its suite, schemas and spec match f0e0f46).
- 2026-12-16: Contract v0.3.0 (agents-web-framework PR head f0e0f46): the example gains
  `invoice.delete`, `invoice.export` and `invoice.send`, and conformance runs 13 files.
  - `ServeOptions.auto_approve_except` (and `App.auto_approve_except`) names gated ops
    that wait for a human even under `auto_approve`; the example lists
    `invoice.delete`, so the suite sees a pending approval. A list of names rather than
    an op-level flag keeps test-only configuration out of op declarations.
  - The example always runs with `cost_budget = 30` units per caller per hour, as the
    reference app requires, so `just example` allows three exports an hour per address.
  - The outside service is named `mail.send`, not `mail`: bifrost requires dotted names
    for services as for ops (rule op-name), and the contract spells the effect target
    the same way. Its implementation is a fake (`examples/invoicing/mail.zig`) that
    answers `msg_` plus a hash of the retry-stable key.
- 2026-12-16: `bifrost contract diff` compares `cost`: `cost_added` (a free op becomes
  priced) and `cost_raised` are breaking, because callers' budgets run out sooner;
  `cost_lowered` and `cost_removed` are not. An absent `cost` counts as 0.
- 2026-12-16: `ctx.external` (outside services). The contract only names the `external`
  effect, so the design is bifrost's own:
  - **Declaring:** `bf.external(.{ name, doc, Request, Response, planned })` declares a
    service. Handlers call `ctx.external(E, req)`, which needs `.external`.
  - **Implementing:** the code that does the I/O is a plain function wired in `main`
    with `ServeOptions.externals = bf.externals(.{ .{ E, impl } })`. Handlers still never
    touch I/O. galdr can supply its own `host.Externals`.
  - **Live mode:** the host calls the service inside the call's transaction (holding the
    store lock), passing `key`, a hash of the op, its Idempotency-Key and the call's
    position. A retry after a failure sends the same key, so services with idempotency
    keys (payment APIs) charge once. A failure is 500 `internal`, retryable, and the
    call's writes roll back; whatever the service already did stays done.
  - **Plan mode:** nothing is called; `planned(req)` stands in. The plan lists an
    `external` effect, `call <service>`.
  - **Commit:** applying a plan's stored writes would skip the call, so a plan that made
    outside calls is committed by running the call live again with the planned input,
    key and ids, after the staleness check. Its `data` can therefore differ from the
    plan's (the real response, not `planned`), a deviation from "returns the same data"
    in contract section 5.
  - **Traces:** the replay record keeps `externals: [{service, request, response}]`;
    replay hands them back and never calls out. The contract's trace document shows
    the calls as `external` effects only.
  - **Tests:** `Harness.stub(E, fn)` answers calls (the simulated Io has no network);
    `Harness.external_calls` lists them. Without a stub a call fails.
  - **Not in the example:** the reference app has no outside service.
- 2026-12-16: Cost budgets (contract sections 3 and 4). An op's `.cost` is what one
  call spends. `ServeOptions.cost_budget = .{ .units, .window_ns }` (default window
  1 h) limits each caller. The spec says neither who a caller is nor how a budget
  renews, so:
  - **Who:** the caller is the peer's IP address (`Request.caller`, set by the
    transport), shared by HTTP and MCP. The contract has no caller identity, and an
    address needs no auth. `ServeOptions.caller_of` (below, added later) changes it.
  - **Window:** fixed, starting at the caller's first charged call. A call that costs
    more than what is left answers 429 `budget_exceeded`, `retryable`, with
    `retry_after` = seconds until the window ends; the refusal itself is free.
  - **What is charged:** every answered call of a priced op (live, plan, commit, a job's
    start, and errors including `invalid_input`), so probing is not free. Replays cost
    0. A job's run is not charged again.
  - **Envelope:** priced ops carry `cost: {units, remaining}`; `remaining` only under
    a budget. Ops without a cost have no `cost` member and are never refused.
  - **Storage:** usage lives in a `budgets` table in the app's database, so it survives
    restarts.
  - **Not tested by the suite:** the reference app declares no costs. Covered by host
    and framework tests, and checked end to end on a server with `invoice.get` priced
    and a 5-unit budget (envelopes validated against the contract's schemas).
  - **Naming:** `App.cost_budget`, not `budget`, because `Request.budget` is already
    the `X-Agent-Budget` token budget.
- 2026-12-16: Jobs (contract 2.1). `bf.op(.{ .job = true, ... })` sets `Route.job` and
  `"job": true` in the descriptor. A live call or commit only decodes the input
  (`Call.validate_only`) before answering 202 `job_started`; business errors arrive in
  the job's `response`, since checking them would mean running the handler twice. Choices
  the spec leaves open:
  - Jobs run one at a time, each under the store lock like any call. The worker in
    `host.Transport.serve` runs `App.runJobs` every `job_poll_ns` (50 ms). So a job frees
    the caller's connection but not the store, and other calls wait while it runs.
  - Tests and `Harness.runJobs` run jobs explicitly, so simulation stays deterministic.
  - A job left `running` by a stopped process runs again on the next poll. Its writes
    were never committed, and replay uses its Idempotency-Key, so ids stay the same.
  - No `progress` yet: a handler has no way to report it, and it would need the lock
    released mid-run.
  - Cancel is `<app> jobs cancel ID`, for queued jobs only; the contract defines no
    HTTP cancel. A retry after a cancel starts a new job.
  - A committed plan's job skips the plan-expiry check when it runs (the token was
    valid when queued) but still answers 409 `plan_stale` if the data changed.
  - A gated job op asks for approval first; approving starts the job, and the approval's
    `response` is then the 202 `job_started` envelope.
  - trace.schema.json had no job outcome, so a start was traced as outcome `error` with
    code `job_started`, status 202. Contract v0.2.0 adds outcome `job_started`, used
    since. The run gets its own trace, named by the job's `trace`.
  - SSE polls the job every 50 ms and sends one event per status change; the transport
    writes them as chunks.
  - The invoicing example declared no job op while the suite pinned it at exactly 6 ops
    (it now has `invoice.totals`, see contract v0.2.0 below). Jobs were covered by the host and framework tests, and were checked end to end on a server
    with `invoice.list` made a job (job and envelope documents validated with the
    contract's schemas).
- 2026-12-16: Conformance pin moved to agents-web-framework v0.2.0 (296d6f0, PR #3): the
  reference app gains the job op `invoice.totals` (a customer's invoice count and total,
  `.job = true`), the suite gains `02-jobs.hurl` and counts 7 ops, trace outcome
  `job_started` is standard, and spec 3.1 describes `cost` and 429 `budget_exceeded` as
  bifrost implements them. A missing customer fails the job with `customer_not_found`
  as its response; the spec allows either that or an immediate 404. bifrost 0.2.0.
- 2026-12-16: `approvals` and `contract diff` bounds were missing from `main`: their
  commits (06a1719, bfd80e2) were made after PR #4's head and dropped when the branch
  was reset. Cherry-picked back; the approval docs had landed in #6 without the code.
- 2026-12-16: v0.1.1 was tagged (9051a4e) with `build.zig.zon` and the example's
  `info.version` still at 0.1.0; both say 0.1.1 from the next commit on `main`. The tag
  was left where it is. Bump both before tagging the next release.
- 2026-12-16: Conformance pin moved to agents-web-framework dd74790 (spec 2.1 now says
  how a call starts a job: 202 `job_started` with a `job` URL, descriptor `"job": true`).
  bifrost did not implement jobs yet (it does now, see above).
- 2026-12-16: `bifrost contract diff` compares JSON Schema bounds (`minLength`,
  `maxLength`, `minimum`, `maximum`, `minItems`, `maxItems`): `bound_tightened` (a
  lower bound raised, an upper bound lowered or added) breaks an input,
  `bound_loosened` breaks an output.
- 2026-12-16: `Call.now_ns` is the call's clock reading, taken once by the host and
  stored as `now_ns` in the replay record; replay hands the recorded value back. Handlers
  (galdr's `now`) read it instead of the system clock, so a call that depends on the time
  replays to the same decision on any later day. Records without `now_ns` replay on the
  replaying `Io`'s clock, as before.
- 2026-12-16: Human-approval gate (contract 2.2). A route's `gated_effects` (the op's
  `money`/`irreversible` effects) make a live call or a commit wait: the handler runs as
  a plan (so input and domain errors come back at once), a pending approval with the
  plan's effects plus the gated ones is stored, and the caller gets 202
  `approval_required` with `approval: "/_agent/approvals/{id}"` (MCP puts it in the
  error payload). Approvals expire after 24 h. A retry with the same Idempotency-Key
  returns the same approval, or the stored result once approved; an expired one is
  replaced. Humans decide with `<app> approvals [list [--all] | approve ID | reject ID]
  [--reason TEXT]` on the app's database (`App.decide`), never over HTTP, so an agent
  cannot approve itself. Approving runs the call live with its key, under a new trace;
  its envelope becomes the approval's `response` and the idempotent result. A rejected
  approval stays 202 for its key; a new key asks again. `AGENT_CONTRACT_AUTO_APPROVE=1`
  (`App.auto_approve`) skips the gate, with a warning at startup. SQLite now waits up
  to 5 s on a locked database, since the CLI and the server share it.
- 2026-12-16: The agent-contract repo is now github.com/aoprisan/agents-web-framework
  (it has no tags); `just conformance` fetches it at a pinned commit (`contract_rev`)
  and `docs/agent-contract.md` is a copy of its spec at that commit. All 9 Hurl files
  pass; CI runs them with Hurl 8.1.0.
- 2026-12-16: Op descriptors follow `op-descriptor.schema.json` (closed): `input_schema`,
  `output_schema`, errors `{code, title, next}`; `/_agent/ops` is a bare array. The
  `http`/`mcp` hints and error `type`/`status`/`path` left the descriptor (they are in
  OpenAPI and in each problem). `breaking` is no longer served; it lives only in the
  `<app> contract` snapshot, which `bifrost contract diff` reads (and still accepts
  snapshots with the old `input`/`output` keys).
- 2026-12-16: Field bounds: a struct may declare `pub const constraints = .{ .field = .{
  .min_len, .max_len, .min, .max, .min_items, .max_items } }`, emitted as JSON Schema
  keywords and enforced by `schema.check` (400 `invalid_input` with the field's
  pointer). Rules constraint-unknown-field and constraint-unknown-bound.
- 2026-12-16: Pagination: an `Output` field `next_cursor: ?[]const u8` goes in the
  envelope, not in `data` or the output schema (rule cursor-type); `ctx.listAfter(T,
  after, limit)` reads one page by id. The example's cursor is the last id returned.
- 2026-12-16: MCP tools are named with `_` for `.`, their inputSchema is the op's input
  schema exactly, and the Idempotency-Key comes from `params._meta.idempotency_key`
  (contract 2.3). Two ops that map to one tool name are a compile error (rule
  mcp-tool-unique). This supersedes the galdr entry below that left dotted names.
- 2026-12-16: The invoicing example matches reference-app/invoicing.md: six ops,
  `duplicate_vat_code`, required `currency` on customer.create, `items`/`next_cursor`
  on customer.search (both declared `.breaking`), untrusted line descriptions in
  invoice.get. Its recorded traces were re-recorded from a running server.
- 2026-12-16: Contract section 7 in the host. `Outcome.ok.next_cursor` is written to
  the envelope as `next_cursor`. `?fields=a,b.c` keeps only the named members of a
  successful `data` (dotted names reach into objects; unknown names are skipped).
  `X-Agent-Budget: N` (tokens, estimated as 4 bytes each) trims a successful envelope
  until it fits: the largest list is halved, repeatedly, then the longest strings are
  shortened to half (at least 32 bytes) with `...`; anything cut sets `truncated: true`.
  The contract does not yet say how to fetch the rest, so nothing more is added.
  Errors are never trimmed. Shaping happens after the call, so traces, idempotent
  replays and plans keep the full data.
- 2026-12-16: MCP: `initialize` answers with an `Mcp-Session-Id` header (random, no
  server state). `tools/call` resolves `invoice_create` to `invoice.create` (contract
  2.3 names tools with `_`) and takes the Idempotency-Key from
  `params._meta.idempotency_key` as well as from the `idempotency_key` argument, so a
  tool's inputSchema can equal the op's input schema. bifrost's own tool list still
  uses dotted names and adds the argument; aligning it is left to bifrost's framework.
- 2026-12-16: Traces follow the pinned agent-contract (7b3e004) trace schema.
  `GET /_agent/trace/{id}` serves `{id, op, mode (call|plan|commit), input, reads
  [{target, key, version}], decision {outcome, status, code?}, effects, started_at,
  duration_ms}`; the earlier document, which replay needs (records read, id seed), moves
  to `GET /_agent/trace/{id}/replay` unchanged. A list read becomes one read per record
  returned (`key` "*", version null, when none). A commit's trace shows the planned
  input and the plan's reads. Refusals of an `/op` request before the handler runs (404
  unknown_op, 405, 428, bad mode) are traced too, so every trace id resolves. An
  idempotent replay returns the stored envelope under its own new trace id, traced with
  outcome `replayed` and no effects (contract section 6).
- 2026-12-15: `minimum_zig_version` lowered to 0.17.0, and CI runs on both 0.17.0 and
  0.17.1. galdr follows roc-platform-template-zig, which pins 0.17.0; bifrost builds and
  its tests pass unchanged there, so 0.17.1 was a stricter floor than needed.
- 2026-12-15: `SQLITE_TRANSIENT` (the all-ones sentinel `(void*)-1`) and the `bind_text`
  destructor parameter are `?*align(1) const fn`: on aarch64 function pointers need 4-byte
  alignment, so `@ptrFromInt(maxInt(usize))` was a compile error there. CI cross-compiles
  for aarch64-linux-musl, aarch64-macos and x86_64-macos (galdr ships those targets).
- 2026-12-15: v0.1.0 tagged before the agent-contract Hurl suite could run (the repo
  was unreachable from the build environment). Unit, simulation and trace-replay
  tests pass, and MCP was checked with the official Python SDK; contract conformance is
  unverified.
- 2026-12-15: M7 `bf.Untrusted(T)` is a wrapper struct (`.value`) whose JSON is
  `{"untrusted": value}` and whose schema is the closed object
  `{"type":"object","properties":{"untrusted":T},"required":["untrusted"],
  "additionalProperties":false,"x-untrusted":true}` (the contract does not say where
  `x-untrusted` goes; it is on the wrapper). It is output-only: an `Input` containing
  one is rule untrusted-in-input, since the caller supplied that text itself. Records
  store the wrapped form; parsing also accepts a bare value so earlier records load.
- 2026-12-15: The invoicing example marks `Customer.name` untrusted. `vat_code` is an
  identifier and stays plain; `Line.description` stays plain because `Line` is part of
  `invoice.create`'s input. The contract snapshot and trace fixtures were re-recorded
  without `.breaking`: nothing had been released.
- 2026-12-15: M6 simulation without norn (github.com/aoprisan/norn was not reachable
  from this environment). `host.Sim` is `std.Io.failing` (no files, network or
  concurrency) with a seeded PRNG and a clock moved only by `advance` or `sleep`. Tests
  drive `App.handle` on it, so the transport (http.zig sockets) is not simulated;
  swap Sim for norn's `Io` when available. `bf.testing.Harness` always runs on Sim
  (seed from `-Dsim-seed`, default 0); `bifrost test --sim` reruns the suite on seeds
  1..8. SQLite stays outside `Io` (`:memory:` does no I/O).
- 2026-12-15: Trace document: `{trace, op, mode (live|plan|commit), input (or input_raw
  when the body is not JSON), idempotency_key, id_seed, replayable, reads, decision,
  effects, started_at, duration_ms}`. `reads` lists what each `get` (`{table, id,
  version, record}`, record null when absent) and `list` (`{table, limit, records[]}`)
  saw, records embedded as JSON; list reads omit records the call wrote itself.
  `decision` is `{status, ok, data}` or `{status, ok, code}`, plus `replayed: true` for
  an idempotent replay. `id_seed` is kept so keyless calls replay to the same ids.
- 2026-12-15: Traces are recorded for operation calls that reach the store lock (HTTP
  run and commit, MCP tools/call), including domain errors, invalid input and
  idempotent replays; refusals before that (404, 405, 428, bad `?mode`) are not, and
  their trace ids answer 404 `trace_not_found`. The newest 10000 are kept, in the app
  database. Traces hold inputs and read records and the endpoint has no auth, like the
  rest of the surface for now. Commit and idempotent-replay traces are not replayable
  (`replayable: false`): a commit's decision comes from a stored plan, not a handler.
- 2026-12-15: Replay compares the decision only (status, ok, data or code), not trace
  ids, tokens or timestamps.
- 2026-12-15: M5 author tooling is a separate `bifrost` executable (`src/cli/`, std
  only) that drives `zig` as a child process; app-specific output (`contract`,
  `agents-md`) comes from the app binary through `bf.run`, because only the app knows
  its ops. `check` reports a bifrost rule error at the first `note:` outside the
  framework (the author's `bf.op` call), not inside `src/root.zig`. handler-io is a
  textual lint over files under an `ops/` directory (std.net, std.fs, std.http,
  std.process, std.posix, std.os, std.Io.Dir/File/net, @cImport; comments ignored).
- 2026-12-15: `test --json` lines: `{"event":"fail","test","message","file","line"}`,
  `{"event":"diagnostic",...}` for compile errors, and a final `{"event":"summary",
  "passed","failed","skipped","total","cached","ok"}`. Zig does not rerun unchanged test
  binaries, so their tests are counted in `cached` (binaries), not in `passed`.
- 2026-12-15: Replay fixtures (`<app>/fixtures/<op>.json`, `{"calls":[{op, input, mode
  (live|plan|commit), key, expect{status, code, replayed}}]}`) are a provisional format
  until M6 records real traces; `Harness.replay` runs them through `App.handle`.
- 2026-12-15: `contract diff` input is `<app> contract` output. Breaking: op removed;
  input field removed, required field added, field made required, enum value removed,
  null no longer accepted; output field removed, field no longer required, enum value
  added, null now possible; any type change; effect kind added; idempotency none →
  key_required. Non-breaking: op/optional field/error added, effects or errors removed.
  An op's breaking changes are acknowledged when its `.breaking` text is set and differs
  from the old one; removed ops by `--allow-removal`.
- 2026-12-15: M4 op descriptor fields (the contract's op-descriptor schema was not
  available): `name, doc, effects, idempotency, cost?, input, output, errors[{code,
  type, title, status, path?, next}], http{call, plan, commit?, headers?}, mcp{tool,
  key_argument?}`. `/_agent/ops` is `{"ops":[descriptor...]}`. Provisional until checked
  against `schemas/op-descriptor.schema.json` and `02-discovery.hurl`.
- 2026-12-15: Per-op fragments are comptime strings; the documents are joined with the
  runtime `ServeOptions.info` (name, description, version, public_url) once at startup.
  OpenAPI declares responses as the envelope (`Success` with `data` = output,
  `default` = `Failure`), plus a `/op/{name}/commit` path for `key_required` ops.
- 2026-12-15: MCP: tool names are the op names (dots are allowed by MCP 2025-11-25 but
  some clients only accept `[A-Za-z0-9_-]`; revisit if one rejects them). Tools that need
  an Idempotency-Key take it as an `idempotency_key` argument (rule mcp-reserved-field
  keeps it free); tools/call runs live only (no plan mode over MCP yet). Results carry
  the output as `structuredContent` (matching `outputSchema`) and as text; failures set
  `isError` with the problem as text. Responses are plain JSON, never SSE; `GET /mcp` is
  405, notifications get 202, batches are rejected. Origins other than localhost and
  `ServeOptions.allowed_origins` get 403 (MCP's DNS-rebinding rule).
- 2026-12-15: JSON Schemas now render optionals as `anyOf [T, null]`; strict clients
  (the MCP SDK validates `structuredContent`) rejected `null` under the old `T` schema.
- 2026-12-15: Agent card follows A2A 0.3 field names (`protocolVersion`, `url`,
  `preferredTransport`, `skills[]`), one skill per operation tagged with its effects.
  `url` defaults to `http://{address}:{port}`.
- 2026-12-15: M3 store API. `Ctx.write(kind, value)` from the skeleton is replaced by
  `read/list/insert/update/delete(T, ...)` (allowed: public names freeze when M3 ships).
  Records are JSON in one `records(tbl, id, version, body)` table; the table name is a
  type's `table` decl or its snake_case name, the id prefix its `id_prefix` decl or the
  table's first three letters. Versions come from one store-wide counter so a delete +
  re-create never looks unchanged. `list` reads are not re-checked at commit.
- 2026-12-15: SQLite does its own file I/O through its VFS, outside `std.Io` (ground
  rule 1). Accepted for now: simulation (M6) will use `:memory:`, which does no file I/O.
  The amalgamation is compiled from the official zip (no translate-c dependency).
- 2026-12-15: One request at a time touches the store: `Store.mutex` is held from the
  idempotency lookup to COMMIT, and the handler runs inside `BEGIN IMMEDIATE`. Simple and
  correct; revisit for throughput.
- 2026-12-15: Plans: writes are buffered (reads see them), `reads` (table, id, version) and
  `writes` are stored with the response data; commit re-checks every version (409
  `plan_stale`, nothing applied), applies the writes verbatim and returns the planned
  data. Tokens are single-use and live 5 minutes (410 `plan_expired`). A commit with a
  different Idempotency-Key, or for another op's token, is 400 `invalid_input`.
- 2026-12-15: Idempotency rows are kept per (op, key) for successful calls of
  `key_required` ops only, including successful commits (so a live retry after
  plan+commit replays the commit). Domain errors and 5xx are not stored: retrying them
  runs the op again, which is safe because nothing was applied. The body is compared by
  SHA-256 of its raw bytes, so re-serialised JSON counts as a different body.
- 2026-12-15: The invoicing example gained `customer.create` and a real
  `customer.search` (case-insensitive substring of name or VAT code, max 20); both are
  provisional until the reference-app spec is available.
- 2026-12-15: M2 extends the op declaration with optional `.paths` (per error, a JSON
  Pointer into Input, checked at comptime) so domain problems carry `path` as in the
  contract example. `.next` entries may be one hint or a tuple of hints. `routes()`
  rejects hints naming ops that are not served (rule next-unknown-op); for that the
  invoicing example gained a minimal read-only `customer.search` whose input shape
  (`{query}`) is a guess until the reference-app spec is available.
- 2026-12-15: Input is decoded in three steps: JSON syntax (path `""` on failure), then
  `schema.check` against the same rules as `schemaOf` (gives the JSON Pointer), then the
  typed parse. `check` fills absent optional members with `null`, because std.json
  otherwise rejects them with MissingField while the schema calls them optional.
- 2026-12-15: 428 is checked before the body is decoded: a missing or empty
  `Idempotency-Key` on a `key_required` op wins over invalid input.
- 2026-12-15: M1 framework problems use `type` = `urn:agent-contract:{code}`; the contract
  only shows the `urn:op:{name}:{code}` form for domain errors. Provisional until M2.
  Responses the contract does not list: 404 `not_found` (path outside the surface),
  405 `method_not_allowed` (non-POST on `/op/*`), 501 `not_implemented` (commit, until
  M3), and 400 `invalid_input` with `path: "?mode"` for a bad `mode`. The envelope omits
  `cost` until budgets land.
- 2026-12-15: Routing and the envelope live in `host.App.handle(arena, Request) Response`,
  free of any transport, so galdr shares them and tests need no socket. `host.Transport`
  is a module offering `serve(io, gpa, *const App, ServeOptions)`; `src/host/http.zig` is
  the only file importing httpz. bifrost builds the `[]Route` table at comptime
  (`bifrost.routes`), and each route decodes with `ignore_unknown_fields = false`.
- 2026-12-15: http.zig pinned to a master commit (f9ee998), which targets Zig 0.17.
  Zig 0.17 unpacks dependencies into a project-local `zig-pkg/` (gitignored).
- 2026-12-15: Target Zig 0.17.1 instead of 0.16.0, before any public API shipped. 0.17
  keeps `std.Io` and `std.process.Init`, and http.zig master targets it (its 0.16 branch
  is frozen). Port: `@typeInfo` structs/enums now expose `field_names`/`field_types`/
  `field_attrs` slices and functions `param_types` instead of `fields`/`params`.
- 2026-12-15: Target Zig 0.16.0 (`std.Io`, `std.process.Init` main) so norn's simulated
  `Io` can drive the server. (Superseded by 0.17.1, above.)
- 2026-12-15: Contract violations in op declarations are compile errors that name a rule
  (`rule idempotency-required`), so author agents can map them to fixes.

## 2026-12-21 — Public embedded sites

`host.ServeOptions.site` and `host.App.site` opt into serving an in-memory
file list after live, discovery, operation and REST routing. The mount
requires a dedicated prefix so an SPA cannot replace unrelated 404s.
Only unmatched GETs participate. Static responses bypass operation
execution and carry no operation envelope or trace. Both transports use
the same lookup. No contract endpoints change.
