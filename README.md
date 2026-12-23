# bifrost

An agent-native web framework for Zig 0.17. You declare each operation once, in its own
file. bifrost derives everything an agent needs to find it, call it safely and recover
from errors: a JSON Schema, an MCP tool, an OpenAPI entry, a dry run, idempotent
retries, actionable errors and a trace of every call.

- **Called by agents.** `POST /op/{name}` returns a JSON envelope. Errors are
  problem+json with a `code`, a `next` op to try and the JSON Pointer of the bad input.
  `?mode=plan` shows the effects without applying them and returns a commit token.
  Discovery (`/llms.txt`, `/_agent/ops`, `/openapi.json`, the agent card, MCP at `/mcp`)
  is generated from the declarations.
- **Written by agents.** Each operation lives in its own file. Contract violations are
  compile errors that name a rule. `bifrost check --json` and `bifrost test --json`
  print one diagnostic per line. `bifrost new op` scaffolds an operation with its tests,
  and `<app> agents-md` writes your app's `AGENTS.md`.
- **Deterministic.** Handlers never touch I/O: they read and write through `ctx`. Every
  call records a trace that replays on exactly what it read. Op tests run on `host.Sim`,
  a simulated `std.Io` with seeded entropy and a manual clock. On the `std_io` transport
  the whole server runs under [norn](https://github.com/aoprisan/norn), a simulated
  world with partitions and faults.

```zig
pub const Op = bf.op(.{
    .name = "invoice.create",
    .doc = "Create a draft invoice for an existing customer.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { customer_id: []const u8, lines: []const Line, currency: Currency = .EUR },
    .Output = struct { invoice_id: []const u8, total_cents: u64 },
    .Errors = error{ CustomerNotFound, CurrencyMismatch },
    .next = .{ .CustomerNotFound = .{ .op = "customer.search", .why = "find the customer's id" } },
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result { ... }
```

## Features

| | |
| --- | --- |
| Plan and commit | `?mode=plan` lists the effects and returns a commit token. `POST /op/{name}/commit` applies it, or answers 409 `plan_stale` / 410 `plan_expired`. |
| Idempotency | Ops with side effects need an `Idempotency-Key`. Record ids derive from the key. A retry replays the response with `Idempotent-Replayed: true`. |
| Errors | Zig error sets become problem+json, with `.next` hints and `.paths` pointers. A bad input gives `invalid_input` with the pointer to the first bad member. |
| Store | SQLite: versioned JSON records through `ctx.read / list / insert / update / delete`. |
| Queries | `ctx.query(Order, .{ .where = .{ .customer = c, .total = .{ .gte = 100 } }, .order_by = .created_ns, .desc = true, .after = in.cursor, .limit = 20 })` returns one page and the cursor of the next. `pub const indexes = .{.{ .customer, .created_ns }};` on the record type keeps it fast as the table grows. |
| Scheduled ops | Ops declared with `.every_ms = 1000` are called by the server itself, once in each interval even if it dies in between, for work that is due at a time. Clients cannot call them. |
| Jobs | Ops declared with `.job = true` answer 202 `job_started`. Their status is at `/_agent/jobs/{id}`, as JSON or server-sent events. Handlers report progress with `ctx.progress`. |
| Approvals | Ops with `money` or `irreversible` effects wait for a human: 202 `approval_required`, then `<app> approvals approve ID`. The running server makes the call. |
| Cost budgets | An op declares `.cost = N`, and `ServeOptions.cost_budget` caps what each caller spends per window (429 `budget_exceeded`). `caller_of` decides who the caller is. |
| Metrics and health | `.metrics = .{ .token = ... }` serves Prometheus metrics; `GET /_agent/health` says whether calls can use the database. See [docs/deployment.md](docs/deployment.md) for running a server. |
| Migrations | `bf.migration("2027-01 cents", InvoiceV1, Invoice, toCents)` in `ServeOptions.migrations` turns stored records into a changed type before the server starts, all or nothing. `<app> migrate --dry-run` tries it. See [docs/migrations.md](docs/migrations.md). |
| Outside services | `bf.external` declares a service and `ctx.external` calls it. In plan mode the call is planned, not made; on replay it gets the recorded response; in tests it is stubbed. Other requests go on while a service answers; calls on the same records wait for each other. |
| Money | `ctx.money(E, request)` moves money through an outside service the same way, listed as a `money` effect; ops declare `.money`, so a human approves first. |
| Traces | Every call (HTTP and MCP) records a trace at `/_agent/trace/{id}`. `bf.testing.Harness.replayTrace` reruns it. The trace, job and approval of a call made with a credential are shown to the same caller only. |
| Retention | A retry with the same key is answered from the stored call for 30 days (`ServeOptions.retry_window_ns`); then the call, its job and its approval are forgotten, and the key makes a new call. The newest 10,000 traces are kept. |
| Untrusted text | `bf.Untrusted([]const u8)` serialises as `{"untrusted": …}`, with `x-untrusted` in the schema, so callers treat it as data. |
| MCP | Streamable HTTP: `tools/list` and `tools/call`, for clients that open with `initialize` (up to 2025-11-25) and for those that do not (2026-07-28). The Origin header is checked. |
| REST routes | `.http = .{ .method = .GET, .path = "/invoices/{invoice_id}" }` also serves an op as a plain HTTP route for clients that are not agents: input from the path, query and body, the output itself as the answer (`201` + `Location`, `204`, `Link: rel="next"`), errors as `application/problem+json` with per-error statuses. Same idempotency, plans, approvals, jobs, budgets and traces. See `docs/rest-bindings.md`. |
| App backends | Bearer accounts (`ctx.issueCredential`, `.auth`), the caller's address and headers (`.context`), CORS, a WebSocket push channel (`ServeOptions.live`, `ctx.notify`), free-form JSON (`bf.Json`, `bf.Maybe`), whole-value and raw bodies, per-route body limits, `ctx.fail` messages and operator-only admin ops. `examples/garden` ports a game's Rust server with them; see `docs/rest-bindings.md` section 9. |
| Transports | http.zig by default. `ServeOptions.transport = .std_io` (or `<app> serve --transport std_io`) serves on `std.Io.net` and `std.http.Server` alone, so the server runs under a simulated `Io`. Both pass the conformance suite. |

bifrost implements [agent-contract](https://github.com/aoprisan/agents-web-framework) v0.3.0
(spec copy in `docs/agent-contract.md`). `just conformance` runs the contract's Hurl
suite against `examples/invoicing`, and all 13 files pass. Deviations and design choices
are listed in `docs/DECISIONS.md`.

## Getting started

You need Zig 0.17.1. Make a directory for the app and add bifrost to it:

```bash
zig init --minimal
```

```bash
zig fetch --save=bifrost https://github.com/aoprisan/bifrost/archive/refs/tags/v0.12.0.tar.gz
```

Replace `build.zig` with the following. It builds the app, installs the `bifrost` CLI
next to it, and forwards `-Dsim-seed`, which `bifrost test --sim` passes:

```zig
const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const bifrost = b.dependency("bifrost", .{
        .target = target,
        .optimize = optimize,
        .@"sim-seed" = b.option(u64, "sim-seed", "Seed for simulated tests (bifrost test --sim)"),
    });

    const exe = b.addExecutable(.{
        .name = "todo",
        .root_module = b.createModule(.{
            .root_source_file = b.path("main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "bifrost", .module = bifrost.module("bifrost") }},
        }),
    });
    b.installArtifact(exe);
    b.installArtifact(bifrost.artifact("bifrost")); // the CLI

    const run = b.addRunArtifact(exe);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run the app (default: serve on :8080)").dependOn(&run.step);

    const tests = b.addTest(.{ .root_module = exe.root_module });
    b.step("test", "Run the app's tests").dependOn(&b.addRunArtifact(tests).step);
}
```

Create `main.zig`:

```zig
const std = @import("std");
const bf = @import("bifrost");
const ops = @import("ops.zig");

pub fn main(init: std.process.Init) !void {
    return bf.run(init, ops.all, .{
        .db_path = "todo.sqlite",
        .info = .{ .name = "todo", .description = "A todo list." },
    });
}

test {
    _ = ops;
}
```

Create `ops.zig`, the list of operations. `bifrost new op` adds each new op above the
marker line:

```zig
pub const all = .{
    // bifrost: new ops go above this line
};

test {
    inline for (all) |o| @import("std").testing.refAllDecls(o);
}
```

Build, then scaffold an operation:

```bash
zig build && ./zig-out/bin/bifrost new op todo.add
```

This creates `ops/todo_add.zig` (the op, a plan-mode test and a replay test) and
`fixtures/todo_add.json`, and registers the op in `ops.zig`. Fill in the declaration and
the handler:

```zig
pub const Todo = struct {
    pub const id_prefix = "todo";
    id: []const u8 = "",
    title: []const u8,
    done: bool = false,
};

pub const Op = bf.op(.{
    .name = "todo.add",
    .doc = "Add an item to the todo list and return its id.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct {
        title: []const u8,
        pub const constraints = .{ .title = .{ .min_len = 1, .max_len = 200 } };
    },
    .Output = struct { id: []const u8 },
    .Errors = error{},
});

pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result {
    return .{ .id = try ctx.insert(Todo, .{ .title = in.title }) };
}
```

Then give the generated tests (`Op.Input{ .title = "milk" }`) and the fixture
(`"input": { "title": "milk" }`) an input. Check and test:

```bash
./zig-out/bin/bifrost check --json && ./zig-out/bin/bifrost test --json
```

```bash
./zig-out/bin/bifrost test --json --sim --seeds 8
```

Serve it on :8080 and call it:

```bash
zig build run
```

```bash
curl -s localhost:8080/op/todo.add -H 'Content-Type: application/json' -H 'Idempotency-Key: k1' -d '{"title":"milk"}'
```

```bash
curl -s 'localhost:8080/op/todo.add?mode=plan' -H 'Content-Type: application/json' -H 'Idempotency-Key: k2' -d '{"title":"eggs"}'
```

```bash
curl -s localhost:8080/llms.txt
```

An agent can also connect over MCP at `http://localhost:8080/mcp`. Other commands:
`zig build run -- contract` prints the contract, `-- agents-md --write AGENTS.md`
writes your app's agent guide, and `-- approvals` and `-- jobs` manage pending
approvals and jobs.

To serve an op to ordinary HTTP clients as well, give it a route:

```zig
pub const Op = bf.op(.{
    .name = "todo.add",
    // ...
    .http = .{ .method = .POST, .path = "/todos", .status = 201 },
});
```

```bash
curl -s localhost:8080/todos -H 'Idempotency-Key: k3' -d '{"title":"bread"}'
```

The answer is the output itself; errors are `application/problem+json`. Tests call
routes with `h.request(.POST, "/todos", .{ .body = ..., .key = ... })`, and
`bifrost new op todo.get --http "GET /todos/{todo_id}"` scaffolds a bound op.

`examples/invoicing` is the full reference app. It shows reads with paging, `.next`
hints, approvals, jobs with progress, costs and an outside service. `examples/garden`
is a whole app with its web page: a shared garden's members, beds, seeds and noticeboard
(`docs/garden.md`), and `examples/economy` a game's backend with conserved money, goods, jobs
that finish later and rewards (`docs/economy.md`).

## Modules

| Module | For |
| --- | --- |
| `bifrost` | The framework applications import. |
| `bifrost_host` | The shared host core (transport, store, idempotency, plans, jobs, approvals, traces). [galdr](https://github.com/aoprisan/galdr) uses it too. |

## The stack

bifrost is the middle of three repositories that make one web framework:

| | |
| --- | --- |
| [galdr](https://github.com/aoprisan/galdr) | Write the app in Roc, as pure functions. Its host is `bifrost_host`. |
| **bifrost** | The server: transport, store, idempotency, plans, jobs, discovery. Also usable from Zig directly. |
| [norn](https://github.com/aoprisan/norn) | The simulated world both are tested in. |

`just stack` in galdr tests the three checkouts against each other.

## Working on bifrost

You need Zig 0.17.1 (0.17.0 works too), [just](https://just.systems), Python 3 and, for the
contract suite, [Hurl](https://hurl.dev) 8.1.0. `just doctor` says what is missing.

`just check` builds, checks formatting and lints. `just test` runs the unit tests.
`just conformance` runs the contract suite. `AGENTS.md` describes the architecture,
the rules and the milestones.

## Status

0.12.0 lets writes at the same time share one wait for the disk, calls ops on a schedule, and speaks
MCP 2026-07-28. 0.11.1 fixes good tokens being refused now and then. 0.11.0 does less work per call, so writes
at full load are 16 to 24% faster, and serves an embedded site at `/` as well as below a prefix. 0.10.0 was about running a server for real:
recovery after crashes, private traces, queries with indexes, migrations, metrics, and other
requests going on while an outside service answers. Read
[the changelog](CHANGELOG.md) before upgrading. Public API names are kept stable:
[docs/compatibility.md](docs/compatibility.md) says what you can rely on when you upgrade. Op tests run on `host.Sim`. `sim/norn` runs a bifrost server on the
`std_io` transport and its clients in a
[norn](https://github.com/aoprisan/norn) world, through partitions and swarm faults
(`just test-norn`), and kills the server mid-call. SQLite does its own I/O, which norn
cannot see, so the database is in memory: `Store.afterCrash` leaves it as a killed
process would. `just power-loss` cuts the power of a real server; a disk fault is not simulated.

## Embed a browser app

Run `just ledger` with Elm 0.19.1 and Zig 0.17, then open
[the ledger](http://127.0.0.1:18127/ui). Use `just ledger std_io` for the
second transport. The invoicing executable includes the compiled JavaScript
and HTML. Plain `zig build` leaves them out and needs no Elm installation.
The ledger reads real invoices through `POST /op/invoice.list`. A fresh
database starts empty. Choose **New invoice** to find or create a customer and save a draft.
Amounts are displayed in cents because this operation omits currency.

To mount your own public frontend, pass this field to `bf.run` or `bf.serve`:

```zig
.site = .{
    .prefix = "/ui",
    .spa = true,
    .files = &.{
        .{ .path = "index.html", .body = @embedFile("web/index.html") },
        .{ .path = "app.js", .body = @embedFile("web/app.js") },
    },
},
```

Use `"/"` for a page at the root, or a prefix without a trailing slash, and absolute
asset URLs such as `/ui/app.js`. GET requests to the prefix (with or without a slash)
serve index.html. Other paths match relative file names literally. With
`.spa = true`, extensionless paths with a bare `text/html` entry in Accept
also serve index.html. API routes take precedence. Files are public and
held in memory. Only embed trusted build outputs. Unknown extensions use
application/octet-stream unless the file supplies `.content_type`.
Run `hurl --test --variable base=http://127.0.0.1:18127 tests/ledger.hurl`
against the running ledger to verify routing.
