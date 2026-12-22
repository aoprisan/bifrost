# Changelog

Why things are as they are: [docs/DECISIONS.md](docs/DECISIONS.md). What stays the same between
versions: [docs/compatibility.md](docs/compatibility.md).

## Unreleased (since 0.9.0)

**Look at these before upgrading**

- Traces, jobs and approvals of a call made with a credential answer 404 to everyone but the
  same subject. A client that read them without its token must send it.
- Finished calls are forgotten after 30 days (`retry_window_ns`); their keys then make new calls.
- A handler that calls an outside service can run several times before its call ends. It must
  depend on nothing but `ctx` and its input.
- Calls are flushed to disk before they are answered. `durable_writes = false` is faster, and a
  power loss can then undo the last answers.
- Only one server can use a database. A second one refuses to start.
- An op's own error named `InvalidCursor` now gets the framework's 400 `invalid_input`.

**New**

- `ctx.query` with filters, order and cursors; `pub const indexes` on record types.
- Migrations: `bf.migration`, `ServeOptions.migrations`, `<app> migrate [--dry-run]`.
- Prometheus metrics (`ServeOptions.metrics`) and `GET /_agent/health`.
- Other requests go on while an outside service answers; calls on the same records wait.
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

- At 500 requests per second with 10% writes: p99 at most 7 ms.
- At most: about 3,500 mixed requests per second, 9,000 with `.trace = .writes`, 2,000 writes.
- An op that reads a whole table stops the others for about 0.1 s per 100,000 records, and
  saving its trace now and then stalls them for 0.2 to 0.4 s.

**Known risks**

- After a crash during an outside call, another call can use the same records before the first
  one's retry comes.
- Exactly one effect at an outside service needs a service that honours the key it is sent.
- `<app> call` holds the database during an outside call.
- There is no way back from a migration except a backup.
- Neither a power loss nor a disk fault is simulated in the tests.
