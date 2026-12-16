# Agent contract v0.1

This is the normative spec shared by bifrost (Zig), galdr (Roc) and lawspeaker (Lean 4).
The source of truth lives in the `agent-contract` repo; each framework repo keeps a copy
in `docs/agent-contract.md` and pins the conformance suite by tag.

The frameworks serve two kinds of agents:

- **Author agents** (Claude Code, Codex, …) write the application. The framework gives
  them one obvious way to do each thing, compiler-enforced rules and JSON diagnostics.
- **Caller agents** use the application over HTTP. The framework gives them typed
  operations, actionable errors, dry runs and discovery.

The words MUST, SHOULD and MAY are used as in RFC 2119.

## 1. Operations

An application is a set of **operations**. Each operation has exactly one declaration
holding:

| Field | Meaning |
| --- | --- |
| `name` | Dotted lowercase verb, e.g. `invoice.create`. Unique. |
| `doc` | One paragraph, written for an agent reader. |
| `input` | Input type. Unknown fields MUST be rejected. |
| `output` | Output type. |
| `errors` | Closed set of domain errors, each with a snake_case `code`. |
| `next` | Per error: operations that help fix it, with a one-line `why`. |
| `effects` | Subset of `read`, `write`, `external`, `money`, `irreversible`. |
| `idempotency` | `none` (read-only ops) or `key_required` (any op with a non-read effect). |
| `cost` | Optional abstract cost units per call. |
| `job` | Optional; `true` when a call runs in the background as a job (section 2.1). |

Every artifact below (OpenAPI, MCP tools, agent card, llms.txt, op descriptor, typed
client) MUST be generated from the declaration. Nothing is written twice by hand.

## 2. HTTP surface

| Path | Method | Purpose |
| --- | --- | --- |
| `/op/{name}` | POST | Call. Body = input JSON. `?mode=plan` = dry run. |
| `/op/{name}/commit` | POST | Apply a plan. Body `{"commit_token": "..."}`. |
| `/mcp` | POST, GET | MCP over Streamable HTTP (section 2.3). One tool per operation. |
| `/openapi.json` | GET | OpenAPI 3.1. |
| `/.well-known/agent-card.json` | GET | A2A agent card. One skill per operation. |
| `/llms.txt` | GET | One line per operation + link to its descriptor. |
| `/_agent/ops` | GET | List of op descriptors. |
| `/_agent/ops/{name}` | GET | Op descriptor (schemas/op-descriptor.schema.json). |
| `/_agent/jobs/{id}` | GET | Long-running op status (schemas/job.schema.json); SSE with `Accept: text/event-stream`. |
| `/_agent/approvals/{id}` | GET | Human-approval gate state (schemas/approval.schema.json). |
| `/_agent/trace/{id}` | GET | Recorded input, reads and decision for one request (schemas/trace.schema.json). |

### 2.1 Jobs

An operation declared with `job: true` (published as `"job": true` in its descriptor)
runs in the background. A live call, or a commit, that passes input validation answers
202 with an envelope whose `error.code` is `job_started` (`retryable` false) and whose
`job` member is the URL of the job document, `/_agent/jobs/{id}`; nothing in the body is
the operation's output. Input and idempotency errors are still answered synchronously.
A retry with the same `Idempotency-Key` and input MUST answer 202 with the same `job`
URL until the job ends, and the job's `response` (with its own status) afterwards, as
section 6 replays. A retry after the job was `cancelled` starts a new job. Plan mode
never starts a job: it answers synchronously, as for any operation. An operation with
`money` or `irreversible` effects gets its approval (section 2.2) before its job starts.
Domain errors (section 4, 422) MAY be answered synchronously or as the `failed` job's
`response`; callers MUST handle both.

A job document has a `status` of `queued`, `running`, `succeeded`, `failed` or
`cancelled`. `succeeded` and `failed` jobs MUST carry `response`, the envelope a
synchronous call would have returned (`ok` true and false respectively); `queued` and
`running` jobs MUST NOT. With `Accept: text/event-stream` the server sends one event per
change, named after the status, whose `data` is the full job document, and closes the
stream after a terminal status. `progress` is optional. This version defines no HTTP
request to cancel a job; a server MAY cancel `queued` jobs by other means.
*(Tested with `invoice.totals`: 202 `job_started`, the job document until `succeeded`,
its `response`, the replay with the same key, the event stream of an
ended job, and plan mode. Not tested: `queued`/`running` events, `failed` and `cancelled` jobs.)*

### 2.2 Approvals

A 202 `approval_required` envelope carries `approval`, the URL of an approval document.
Its `status` is `pending`, `approved`, `rejected` or `expired`; `effects` lists what the
call will apply and holds at least one `money` or `irreversible` effect. `approved` and
`rejected` approvals MUST carry `decided_at`; `pending` ones MUST NOT. Once approved the
server runs the call and stores its envelope in `response`. A human's `reason` is free
text and is wrapped as untrusted (section 8).

A gated call runs its logic without applying anything before asking, so input,
idempotency and domain errors are answered at once and no approval is created for them.
A retry with the same `Idempotency-Key` and input answers 202 with the same `approval`
URL while the approval is `pending`, and the stored `response` once the call ran; the
same key with another input answers 422 `idempotency_key_reused`. Plan mode needs no
approval: it applies nothing and answers 200 with the plan. The request that asked for
approval is traced with outcome `approval_required` (section 9).
*(Tested with `invoice.delete`, which the reference app never approves on its own: the
202 envelope, the `pending` approval document, the retry, key reuse, a domain error,
plan mode and the trace. Not tested: `approved`, `rejected` and `expired` approvals,
which need a human.)*

### 2.3 MCP

`/mcp` speaks MCP over Streamable HTTP. To keep three implementations identical and
testable, the contract pins the choices MCP leaves open:

- The server MUST support protocol version `2025-11-25`.
- A POST carrying one JSON-RPC request MUST be answered with `Content-Type:
  application/json`, not an SSE stream. A notification gets 202 with no body.
- The `initialize` response MUST carry an `Mcp-Session-Id` header; later requests send
  it back, along with `MCP-Protocol-Version`.
- `initialize` declares the `tools` capability.
- `tools/list` returns every tool in one page (no `nextCursor`), one per operation:
  - `name` is the operation name with each `.` replaced by `_` (`invoice.create` →
    `invoice_create`), because some clients reject dots in tool names. A framework MUST
    reject an app in which two operations map to the same tool name. *(Not covered:
    framework-side check.)*
  - `description` equals the descriptor's `doc`.
  - `inputSchema` equals the descriptor's `input_schema`, value for value.

## 3. Envelope

Every `/op/*` response body is an envelope (schemas/envelope.schema.json). Framework
errors (section 4) use `type` `urn:agent-contract:{code}`; domain errors use
`urn:op:{op}:{code}`.

```json
{ "ok": true, "data": { }, "trace": "tr_…", "truncated": false, "cost": { "units": 1, "remaining": 999 } }
```

### 3.1 Cost

An operation whose descriptor has a `cost` reports `cost: { "units", "remaining"? }` in its
envelopes: `units` is what this call spent (0 for a replay or a refused call) and
`remaining` what the caller has left, present only when the server enforces a budget.
Who a caller is (an address, a credential) and how a budget renews are the server's
choice; a call the caller cannot afford answers 429 `budget_exceeded`, `retryable` true,
with `retry_after` the seconds until the budget renews. Operations without a `cost`
have no `cost` member. *(Tested with `invoice.export` under the reference app's
budget of 30 units: `units` and `remaining` on three calls, then 429 `budget_exceeded`
with `retry_after` and `units` 0, and no `cost` on an operation without one.)*

In plan mode the success envelope also carries:

```json
"plan": { "effects": [ { "kind": "insert", "target": "invoice", "summary": "insert invoice inv_81" } ],
          "commit_token": "ct_…", "expires_at": "2026-12-15T12:05:00Z" }
```

A failure carries `error` instead of `data` (schemas/problem.schema.json, RFC 9457 plus
extensions):

```json
{ "ok": false, "trace": "tr_…",
  "error": { "type": "urn:op:invoice.create:customer_not_found", "code": "customer_not_found",
             "title": "Customer not found", "path": "/customer_id", "retryable": false,
             "next": [ { "op": "customer.search", "why": "find the id by name" } ] } }
```

## 4. Status codes and framework error codes

| HTTP | `code` | When |
| --- | --- | --- |
| 200 | – | Success (including plan mode). |
| 202 | `approval_required` | `money`/`irreversible` effect awaiting a human; body has `approval` URL (section 2.2). |
| 202 | `job_started` | The call runs as a job (section 2.1); body has `job` URL. |
| 400 | `invalid_input` | Schema violation; `path` = JSON Pointer of the first bad field (of the missing field, when a required one is absent). |
| 404 | `unknown_op` | No such operation; `next` lists close names. |
| 409 | `plan_stale` | Data read by the plan changed before commit. |
| 410 | `plan_expired` | Commit token expired or already used. |
| 422 | domain code | A declared domain error. |
| 428 | `idempotency_key_required` | Non-read op called without `Idempotency-Key`. |
| 429 | `budget_exceeded` | Cost budget exhausted (section 3.1); `retry_after` set. |
| 500 | `internal` | Bug. `retryable` true only for transient faults. *(Not covered: no way to cause one.)* |

## 5. Plan and commit

1. Caller sends `?mode=plan` with an `Idempotency-Key`.
2. Server runs the full logic, applies no effect, returns `data` (as it would be) and `plan`.
3. `POST /op/{name}/commit` with the token and the same `Idempotency-Key` applies exactly
   the planned effects and returns the same `data`. A plan with `external` effects made
   no outside call, so its commit makes them: `data` that depends on an outside
   response (a charge id) MAY then differ from the plan's. *(Tested with `invoice.send`:
   the plan lists the `external` effect, and its commit answers with a message id and
   traces the effect.)*
4. If any value the plan read has changed, commit returns 409 `plan_stale` and applies nothing.

Ids created by a plan MUST be derived from the idempotency key so that plan and commit
report the same ids.

## 6. Idempotency

A repeated `Idempotency-Key` for the same op and same body returns the stored response
with header `Idempotent-Replayed: true`. Only `trace` differs: the replay gets its own
trace, whose `decision.outcome` is `replayed` and whose `effects` is empty. The same key with a different body returns 422
`idempotency_key_reused`.

## 7. Token budget

Requests MAY send `X-Agent-Budget: <approx tokens>` and `?fields=a,b.c`. Lists use
`cursor`/`next_cursor`. A trimmed response sets `truncated: true` and says how to fetch
the rest. Servers MUST NOT cut data silently. *(Tested: `fields` with top-level names,
`cursor`/`next_cursor`, and `truncated: true` under a small budget. Not tested: dotted
`fields`, and how the response says to fetch the rest, which this version does not define.)*

## 8. Untrusted text

Output fields holding free text supplied by users or third parties MUST be serialised as
`{"untrusted": "…"}`. Descriptors mark them with `"x-untrusted": true`.

## 9. Traces

Every response has a `trace` id. `/_agent/trace/{id}` returns a trace document
(schemas/trace.schema.json):
`{ "id", "op", "mode", "input", "reads", "decision", "effects", "started_at", "duration_ms" }`.

- `mode` is `call`, `plan` or `commit`.
- `reads` lists every value the handler read through the framework as
  `{ "target", "key", "version" }`, in order; `version` is `null` when nothing was found.
  Commit compares these versions to decide `plan_stale` (section 5).
- `decision` is `{ "outcome", "status", "code"? }` with `outcome` one of `ok`, `error`,
  `approval_required`, `job_started`, `replayed`; `code` is required when `outcome` is
  `error`. A job's run (section 2.1) has its own trace, named by the job's `trace`.
- `effects` lists the effects actually applied (same shape as plan effects), so it is
  empty for plan mode, errors and replays.

A framework MUST be able to replay a trace in tests and get the same decision.
*(Not covered by the suite: replay happens in a framework's own tests.)*

## 10. Author-agent requirements

Each framework MUST provide:

- `check --json`: compile/contract diagnostics as JSON lines
  `{"file","line","col","rule","message","fix"}`.
- `test --json`: test results as JSON lines.
- `new op <name>`: scaffolds the op file, a plan-mode test and a replay fixture.
- `contract diff <old> <new>`: fails on breaking changes not marked in the declaration.
- A generated `AGENTS.md` section listing the app's operations and rules.
- One operation per file; handlers never perform I/O except through the framework.
