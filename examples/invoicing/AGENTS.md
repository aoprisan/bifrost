# invoicing

Reference app for the agent contract. The section below is generated; regenerate it
with `zig build && ./zig-out/bin/invoicing agents-md --write examples/invoicing/AGENTS.md`
from the repository root (`just agents-md`).

<!-- bifrost:begin -->
<!-- Generated from the op declarations by `<app> agents-md`; edit the ops, not this section. -->

## invoicing: operations

Reference invoicing app for the agent contract: customers and draft invoices, amounts in integer cents.

| Operation | Effects | Idempotency | Errors → next | HTTP route |
| --- | --- | --- | --- | --- |
| `customer.create` | write | key_required | `duplicate_vat_code` → `customer.search` | `POST /customers` |
| `customer.search` | read | none | none |  |
| `invoice.create` | write | key_required | `customer_not_found` → `customer.search`; `currency_mismatch` → `customer.search` | `POST /invoices` |
| `invoice.get` | read | none | `invoice_not_found` → `invoice.list` | `GET /invoices/{invoice_id}` |
| `invoice.list` | read | none | none | `GET /invoices` |
| `invoice.issue` | write, irreversible | key_required | `invoice_not_found` → `invoice.list`; `already_issued` → `invoice.get` | `POST /invoices/{invoice_id}/issue` |
| `invoice.totals` | read (job) | none | `customer_not_found` → `customer.search` |  |
| `invoice.delete` | write, irreversible | key_required | `invoice_not_found` → `invoice.list`; `already_issued` → `invoice.get` | `DELETE /invoices/{invoice_id}` |
| `invoice.export` | read | none | `invoice_not_found` → `invoice.list` |  |
| `invoice.send` | external | key_required | `invoice_not_found` → `invoice.list`; `not_issued` → `invoice.issue` |  |

## Rules for changing this app

- One operation per file under `ops/`, exporting `pub const Op = bf.op(...)` and
  `pub fn handle(ctx: *bf.Ctx, in: Op.Input) Op.Result`, registered in `ops.zig`.
  `bifrost new op <name>` creates the file, a plan-mode test and a replay fixture.
- Handlers reach data only through `ctx` (`read`, `list`, `insert`, `update`,
  `delete`) and allocate from `ctx.arena`. Outside services go through
  `ctx.external(E, request)` with `E = bf.external(...)` (op effect `.external`), or
  `ctx.money(E, request)` when the call moves money (op effect `.money`); their
  implementations live outside `ops/` and are wired in `main` with
  `.externals = bf.externals(...)`. Tests stub them with `Harness.stub`. Importing `std.net`, `std.fs`, `std.http`,
  `std.process`, `std.posix` or `std.Io.Dir`/`File`/`net` in an op file is rule
  `handler-io`; a second `bf.op` in one file is rule `one-op-per-file`.
- Any effect other than `.read` needs `.idempotency = .key_required`
  (rule `idempotency-required`).
- Ops with `.money` or `.irreversible` effects wait for a human: callers get 202
  `approval_required`, and `<app> approvals [list | approve ID | reject ID]`
  decides. Test them with `Harness.approve` / `Harness.decide`.
- Ops declared `.job = true` run in the background: callers get 202 `job_started`
  with a `job` URL. A long job reports `ctx.progress(done, total, message)`, which
  callers see in the job document. Test them with `Harness.runJobs` and `Harness.job`;
  `<app> jobs [list [--all] | cancel ID]` shows and cancels them.
- `.cost = N` makes each call spend N units of the caller's budget
  (`ServeOptions.cost_budget`, per caller and window; the caller is the peer IP
  address unless `ServeOptions.caller_of` says otherwise, e.g.
  `bf.host.callers.credential`); callers get 429 `budget_exceeded` with
  `retry_after` once it is spent. Test with `Harness.cost_budget`.
- Output and record fields holding text from users or third parties are
  `bf.Untrusted([]const u8)`, sent as `{"untrusted": ...}`; set them with
  `bf.untrusted(text)` and read `.value`. Not allowed in `Input`
  (rule `untrusted-in-input`).
- `.next` hints must name declared errors and served ops; `.paths` must point into
  the input (rules `next-unknown-error`, `next-unknown-op`, `path-unknown-field`).
- `.http = .{ .method = .GET, .path = "/things/{id}" }` also serves an op as a plain
  HTTP route (REST binding) for clients that are not agents: input from the path,
  query and body, the output itself as the answer, errors as problem+json with the
  statuses in `.errors` (else 422). Rules `http-*`; test with `Harness.request`.
- A breaking change to a published op needs `.breaking = "why"` in its declaration,
  or `bifrost contract diff` fails; removing an op needs `--allow-removal`.
- Replay fixtures live in `fixtures/<op>.json` and run with `Harness.replay`. Traces
  from a running app (`GET /_agent/trace/{id}/replay`) go in `fixtures/traces/` and must
  replay to the same decision with `Harness.replayTrace`.

## Loop

Run `bifrost check --json` and `bifrost test --json` after every change; fix every
line they print. Before release: `<app> contract > new.json` and
`bifrost contract diff old.json new.json`.
<!-- bifrost:end -->
