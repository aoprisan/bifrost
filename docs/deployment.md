# Deployment

One process and one SQLite file on one machine. A second server on the same file waits 15 s
for the first to end and then exits with `DatabaseInUse`: calls that wait for outside
services claim their records in memory ([DECISIONS.md](DECISIONS.md), 2026-12-22). The empty
file `app.sqlite-server` holds that lock; leave it there. The stop, kill, backup, restore and empty-root
steps below were run on 2026-12-22 on both transports. The systemd and Caddy files are
examples that were not run.

## Build

```bash
zig build -Doptimize=ReleaseSafe -Dtarget=x86_64-linux-musl
```

The result is one static file (about 14 MB with debug info). It runs in an empty root
directory, so a container image can be `FROM scratch` with the binary and a volume for the
database. Add CA certificates if the app calls HTTPS services. Keep ReleaseSafe: its checks
turn a bug into a crash instead of wrong data.

The app decides its options in `main`. The ones a deployment sets:

| Option | Set it to |
| --- | --- |
| `address` | `0.0.0.0` in a container. The default, `127.0.0.1`, suits a proxy on the same machine. |
| `db_path` | A file on a local disk, not a network share: SQLite's write-ahead log needs shared memory. |
| `info.public_url` | The address clients use, shown in the agent card. |
| `caller_of` | Behind a proxy with `cost_budget`: `host.callers.forwardedFor(&.{"127.0.0.1"})` or `host.callers.credential`. Otherwise all callers share the proxy's budget. |
| `trusted_proxies` | The proxy's address when it is not on this machine. |
| `metrics` | `.{ .token = ... }`, see below. |
| `auto_approve` | Never in production. |
| `durable_writes` | Leave it on unless losing the last calls in a power loss is acceptable (see Durability). |
| `group_commit` | Leave it on. Off, every write waits for the disk alone, and nobody sees a write before it is on the disk. |

## Run

```ini
[Service]
ExecStart=/opt/app/app serve
WorkingDirectory=/var/lib/app
User=app
StateDirectory=app
Restart=always
RestartSec=2
TimeoutStopSec=60
NoNewPrivileges=yes
ProtectSystem=strict

[Install]
WantedBy=multi-user.target
```

**Stopping.** On SIGTERM the server stops accepting and exits with 0.

- `.httpz` finishes the calls it has, outside calls included: give it longer than the slowest
  service may take (`TimeoutStopSec`).
- `.std_io` stops at once. A call that was waiting for a service answers 503 `shutting_down` and
  nothing is applied. The service may have acted: a retry sends it the same key.
- On both, a running job that waits for a service is cut short, and waiting jobs are left.
  They run after the restart, the first with the same key for its outside calls. A job that
  only computes is finished first.
- Killing it loses no committed call. A job that was running starts again, as above.

**A job during which the process dies** three times is given up: it fails with
`job_abandoned`, a warning is logged, and the next job runs. Orderly stops do not count.
Nothing it wrote was applied, but an outside service it calls may have acted.

## TLS and what to expose

The server speaks plain HTTP. Put a proxy in front, for example Caddy:

```
app.example.com {
    @private path /metrics /_agent/health
    respond @private 404
    reverse_proxy 127.0.0.1:8080 {
        flush_interval -1
    }
}
```

`flush_interval -1` passes job events on as they come.

### Who can use what

`just access` tests these with two users, an anonymous caller and an operator, on both
transports.

| What | Who can use it |
| --- | --- |
| Ops without `.auth`: `/op/*`, REST routes, `/mcp` | Everybody. The op does not learn who calls, and does not look at a credential. |
| Ops with `.auth = .required` | Callers with a valid credential; others get 401, and nothing runs, is written or is called outside. |
| Ops with `.auth = .optional` | Everybody; the op learns who calls, or that nobody it knows does. |
| Commit of a plan | Its caller; for others its token is unknown (410). |
| `/_agent/trace/*`, `/_agent/jobs/*`, approvals | The caller only, when the op has `.auth` and a credential was sent. Otherwise whoever knows the id. Traces hold inputs and outputs. |
| The trace of an anonymous call that answered a credential (a registration) | The credential's subject. |
| The live channel | Callers with a credential, or everybody with `live.auth = false`. Its commands run ops with `.live`, which no other way reaches. |
| `/_agent/ops`, `/openapi.json`, `/llms.txt`, `/.well-known/agent-card.json` | Everybody: they publish the contract. |
| Files of `ServeOptions.site` | Everybody. Only the listed files exist, and they cannot take an op's path. |
| `/_agent/health` | Everybody. It says only whether the database can be used. |
| `/metrics` | Off by default; everybody unless it has a token. |
| Admin ops (`bf.runWith`), `<app> approvals`, `call`, `jobs`, `migrate` | Whoever can run the binary and write the database file. Not reachable over HTTP, nor listed there. |

What the framework does for a credential: it keeps only the hash, puts `<credential>` in its
place in traces, and closes a subject's live connections (code 1008) when an op revokes its
credentials. An op run by `<app> call` is another process: connections stay open until the
server restarts.

What is left to the app:

- **Whose records a caller may use.** `ctx.caller()` says who calls; compare it with the
  record's owner in every op, and answer "not found" for another's.
- **What a stored answer holds.** The URL of a job or approval that an anonymous call started
  gives its answer to whoever has it. Issue credentials from a plain call instead.
- **Browsers.** `ServeOptions.cors` decides which pages may *read* answers, and
  `allowed_origins` who may use `/mcp`. Neither keeps a page from sending a request to a REST
  route whose key is optional, nor from opening the live channel. Give ops that matter
  `.auth`: a page cannot send a credential it does not have.
- **Size.** Requests over `max_body` (1 MiB, or the route's own) answer 413 before anything
  runs. How many requests a caller may send is the proxy's to limit; `.cost` limits only what
  ops declare.

## Watch

`GET /_agent/health` answers 200 when a call could use the database and 503 when not, for
instance after another version migrated it. It waits for the store like a call, so give the
check a timeout.

`ServeOptions.metrics` serves Prometheus metrics at `/metrics`, counted since the start:

```zig
.metrics = .{ .token = init.environ_map.get("METRICS_TOKEN") orelse return error.NoMetricsToken },
```

| Metric | Look at it when |
| --- | --- |
| `bifrost_calls_total{op,mode,status}` | `status="5xx"` grows. `mode="job"` is a job's run. |
| `bifrost_call_seconds{op}` | An op got slow. Waiting and outside calls are included. |
| `bifrost_store_wait_seconds` | Everything got slow: calls queue for the store, usually behind one op that scans a big table. Declare an index. |
| `bifrost_store_hold_seconds` | One call or job stops all others: how long the lock was held at a stretch. The rate of its `_sum` is the share of time the store is busy; near 1, the server is at its limit. |
| `bifrost_outside_calls_total{service,outcome}`, `bifrost_outside_call_seconds{service}` | A service fails or is slow. |
| `bifrost_jobs{status}`, `bifrost_oldest_queued_job_seconds` | Jobs pile up. They run one at a time. |
| `bifrost_approvals_pending` | Calls wait for a human. |
| `bifrost_database_bytes` | The disk fills. |
| `bifrost_http_responses_total{status}`, `bifrost_live_connections`, `bifrost_start_time_seconds` | Traffic, open live connections, restarts. |

A first set of alerts: health failing for a minute, any 5xx rate, the oldest queued job over
your limit, and a restart you did not make.

Logs go to standard error.

## Approve

```bash
app approvals
app approvals approve ap_... --reason "checked with Ana"
```

The running server makes the call and the command waits for the end; the server goes on
meanwhile. Interrupting the command does not stop the call. Without a server the command
makes the call itself.

When the call fails for a passing reason, such as a service that is down, the command exits
with 1 and the approval stays pending: approve it again, and the service gets the same key.
The same goes for a call during which the server died.

`app call` makes its call in its own process and holds the database while a service answers,
so the server's writes wait, and fail after 5 s. Stop the server first for ops that call
services.

## Back up and restore

```bash
sqlite3 app.sqlite ".backup backup.sqlite"
```

This is safe while the server runs and takes writes. Do not copy the file with `cp`: recent
commits may still be in `app.sqlite-wal`. Copy backups to another machine.

To restore: stop the server, move `app.sqlite`, `app.sqlite-wal` and `app.sqlite-shm` away,
put the backup in place as `app.sqlite`, start. Records, retry keys, plans, approvals and jobs
are as they were at the backup. Two consequences:

- Calls made after the backup are gone, but services outside still acted on them. A client
  that retries with its old key runs the call again, with the same key for the service.
- Records in memory (`durability = .memory`) are empty after any restart.

**Durability.** An answered call is on the disk: neither a killed process nor a power loss
undoes it, as long as the disk keeps what it said it wrote. `durable_writes = false` saves the
wait on a slow disk, and then a power loss can undo the last calls after they were answered
([SQLite's documentation](https://www.sqlite.org/pragma.html#pragma_synchronous)). Calls at the
same time share that wait (`group_commit`), and a read may show a write up to one wait before it is
on the disk. If the disk refuses a flush, writes answer 500 and `/_agent/health` 503 until a restart:
find out what is wrong with the disk first. Traces, cost
budgets, "last seen" times and what tasks write through `Feed` never wait, so a power loss can
undo the last of them.

## When the server dies during an outside call

The charge may have happened while its record was not written. What finishes the call:

| The call ran as | After the restart |
| --- | --- |
| A call | The client sends it again with the same key. |
| A plan's commit | The client sends the commit again with the same key. |
| A job, also one from a commit or an approval | The server runs it again by itself, three times at most. |
| An approval | It is `pending` again for a human to approve, or `approved` if its writes were applied. |

Each asks the service with the same `key` as before, so **the service must deduplicate by that
key**: send it as the service's idempotency key. With a service that has none, a crash between
its act and its answer makes it act twice.

Until then the records the call used wait for it, for 10 minutes from the start
(`in_doubt_ns`). A call that would change them, or ask a service on their account, gets 503
`records_in_doubt` with `retry_after`; reads go on, and a job goes back to the queue. The server
logs how many calls were cut off. After the 10 minutes others may go ahead, so a client that
gives up, or sends a new key later, can still cause a second charge. Have clients keep the key
until they have an answer, and give the service an identifier of its own to reject duplicates
by, such as the invoice number, if it takes one.

`just crash` kills a server at each of these points and checks the result.

## Upgrade

What stays the same between versions: [compatibility.md](compatibility.md).

1. Back up.
2. If the version has [migrations](migrations.md), try them: `<app> migrate --dry-run`.
3. Compare the contract with the last release: `bifrost contract diff`.
4. Replace the binary and restart. There is a short gap: two versions must not run on one
   database.
5. To go back after a migration, restore the backup. Without one the old binary can take the
   database back: v0.8.1 and v0.9.0 both did, and answered retries of calls the new version
   had made. Go back with no call waiting to be run (`app approvals`, `app jobs` show none):
   an old version does not know every state a newer one writes.

`just upgrade` opens databases written by v0.8.1, v0.9.0, v0.10.0, v0.11.0, v0.11.1 and v0.12.0 (`tests/fixtures`): records, retries,
plans, approvals, jobs and traces are as the old version left them, and a job it left
unfinished ends. Older versions were not tried. To add a release, build its invoicing example
and record: `python3 tests/upgrade.py record OLD/zig-out/bin/invoicing v0.13.0`.

## Capacity and retention

- Calls take turns at the store, writes and reads alike. On 4 slow virtual processors, with
  100,000 records, that allowed about 3,500 requests per second with 10% writes, or 9,000 with
  `.trace = .writes`, and 2,300 writes ([bench.md](bench.md)). Yours depend on your ops and disk:
  watch the rate of `bifrost_store_hold_seconds_sum`.
- Ops with `.every_ms` run one after another, each as a call of its own. Those that find nothing to
  do cost a read. A failure is in the log and in `bifrost_calls_total`, and keeps its trace.
- Ops that only read run beside the others, at most `readers` (4) at once. One that also writes
  holds up the rest while it reads: about 0.1 s per 100,000 records, also as a job. Read by an
  index or a page at a time.
- A trace holds everything its call read. Give an op that reads much `.trace = .writes` (or
  `.errors`). Past 1 MiB (`max_replay`) it cannot be replayed.
- A call that waits for a service occupies a thread. `.httpz` has 256: beyond that many slow
  calls at once, every other request waits, the health check too. `.std_io` starts a thread
  per connection.
- Request bodies are limited to 1 MiB (`max_body`).
- Finished calls, jobs and approvals are kept 30 days (`retry_window_ns`) and the last
  10,000 traces. Traces are written for reads too; `.trace = .writes` saves that work.
- Records are kept until an op deletes them. Deleting frees space for reuse inside the file;
  the file does not shrink.
