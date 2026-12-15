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

Every artifact below (OpenAPI, MCP tools, agent card, llms.txt, op descriptor, typed
client) MUST be generated from the declaration. Nothing is written twice by hand.

## 2. HTTP surface

| Path | Method | Purpose |
| --- | --- | --- |
| `/op/{name}` | POST | Call. Body = input JSON. `?mode=plan` = dry run. |
| `/op/{name}/commit` | POST | Apply a plan. Body `{"commit_token": "..."}`. |
| `/mcp` | POST, GET | MCP over Streamable HTTP. One tool per operation. |
| `/openapi.json` | GET | OpenAPI 3.1. |
| `/.well-known/agent-card.json` | GET | A2A agent card. One skill per operation. |
| `/llms.txt` | GET | One line per operation + link to its descriptor. |
| `/_agent/ops` | GET | List of op descriptors. |
| `/_agent/ops/{name}` | GET | Op descriptor (schemas/op-descriptor.schema.json). |
| `/_agent/jobs/{id}` | GET | Long-running op status; SSE with `Accept: text/event-stream`. |
| `/_agent/approvals/{id}` | GET | Human-approval gate state. |
| `/_agent/trace/{id}` | GET | Recorded input, reads and decision for one request. |

## 3. Envelope

Every `/op/*` response body is an envelope (schemas/envelope.schema.json):

```json
{ "ok": true, "data": { }, "trace": "tr_…", "truncated": false, "cost": { "units": 1, "remaining": 999 } }
```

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
| 202 | `approval_required` | `money`/`irreversible` effect awaiting a human; body has `approval` URL. |
| 400 | `invalid_input` | Schema violation; `path` = JSON Pointer of the first bad field. |
| 404 | `unknown_op` | No such operation; `next` lists close names. |
| 409 | `plan_stale` | Data read by the plan changed before commit. |
| 410 | `plan_expired` | Commit token expired or already used. |
| 422 | domain code | A declared domain error. |
| 428 | `idempotency_key_required` | Non-read op called without `Idempotency-Key`. |
| 429 | `budget_exceeded` | Cost budget exhausted; `retry_after` set. |
| 500 | `internal` | Bug. `retryable` true only for transient faults. |

## 5. Plan and commit

1. Caller sends `?mode=plan` with an `Idempotency-Key`.
2. Server runs the full logic, applies no effect, returns `data` (as it would be) and `plan`.
3. `POST /op/{name}/commit` with the token and the same `Idempotency-Key` applies exactly
   the planned effects and returns the same `data`.
4. If any value the plan read has changed, commit returns 409 `plan_stale` and applies nothing.

Ids created by a plan MUST be derived from the idempotency key so that plan and commit
report the same ids.

## 6. Idempotency

A repeated `Idempotency-Key` for the same op and same body returns the stored response
with header `Idempotent-Replayed: true`. The same key with a different body returns 422
`idempotency_key_reused`.

## 7. Token budget

Requests MAY send `X-Agent-Budget: <approx tokens>` and `?fields=a,b.c`. Lists use
`cursor`/`next_cursor`. A trimmed response sets `truncated: true` and says how to fetch
the rest. Servers MUST NOT cut data silently.

## 8. Untrusted text

Output fields holding free text supplied by users or third parties MUST be serialised as
`{"untrusted": "…"}`. Descriptors mark them with `"x-untrusted": true`.

## 9. Traces

Every response has a `trace` id. `/_agent/trace/{id}` returns
`{ "op", "input", "reads", "decision", "effects", "started_at", "duration_ms" }`.
A framework MUST be able to replay a trace in tests and get the same decision.

## 10. Author-agent requirements

Each framework MUST provide:

- `check --json`: compile/contract diagnostics as JSON lines
  `{"file","line","col","rule","message","fix"}`.
- `test --json`: test results as JSON lines.
- `new op <name>`: scaffolds the op file, a plan-mode test and a replay fixture.
- `contract diff <old> <new>`: fails on breaking changes not marked in the declaration.
- A generated `AGENTS.md` section listing the app's operations and rules.
- One operation per file; handlers never perform I/O except through the framework.
