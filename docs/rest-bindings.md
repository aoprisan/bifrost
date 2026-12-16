# Design: plain HTTP routes (REST bindings)

Status: proposed, not implemented. galdr gets the same feature through `bifrost_host`;
its side is in galdr's `docs/rest-bindings.md`.

## 1. Goal

Let one bifrost app also serve an ordinary HTTP API (`GET /invoices/{id}`,
`POST /invoices`, `DELETE /invoices/{id}`) for clients that are not agents: browsers,
mobile apps, curl, other services. These clients should not need to know the agent
envelope or `POST /op/{name}`.

What must stay true:

- **One declaration per operation.** A REST route is another way into an op, not a
  second handler. Schemas, checks, errors, effects and docs are written once.
- **Same guarantees.** Unknown-field rejection, idempotency, plan/commit, approvals,
  jobs, cost budgets and traces work the same through a REST route.
- **The agent contract is untouched.** `/op/*`, `/mcp` and discovery behave exactly as
  they do now, and `just conformance` passes unchanged. REST bindings are an extension
  beyond agent-contract and are recorded in `docs/DECISIONS.md`.
- **Handlers still never touch I/O.** Nothing in this design gives a handler the request
  or the response.

Out of scope: hand-written handlers that build their own responses (webhooks with
signatures, HTML, file uploads, raw streaming), auth and CORS middleware. They are
listed in section 9.

## 2. What blocks it today

| Where | Limit |
| --- | --- |
| `App.route` (`src/host/root.zig`) | Knows only `/mcp`, the discovery GETs and `POST /op/{name}[/commit]`; everything else is 404, any non-POST on `/op` is 405. |
| `host.Request.Method` | `{ GET, POST, other }`; `http.zig:toHost` maps PUT, PATCH and DELETE to `other`. |
| Input | Only the JSON body. The query string is read only for `mode`. No path parameters. |
| `host.Response` | Always the envelope (or problem in an envelope); one fixed status per outcome; headers limited to `Content-Type`, `Idempotent-Replayed` and `Mcp-Session-Id`. |
| `host.Route` | Name, call, idempotency, gates, job, cost. No method or path. |

## 3. Declaring a binding

An op gains an optional `.http` field:

```zig
pub const Op = bf.op(.{
    .name = "invoice.get",
    .doc = "Fetch one invoice by id.",
    .effects = &.{.read},
    .Input = struct { invoice_id: []const u8 },
    .Output = Invoice,
    .Errors = error{InvoiceNotFound},
    .http = .{ .method = .GET, .path = "/invoices/{invoice_id}" },
});

pub const Op = bf.op(.{
    .name = "invoice.create",
    // ... as today ...
    .http = .{ .method = .POST, .path = "/invoices", .status = 201,
               .location = "/invoices/{invoice_id}" },
});
```

`bf.Http` (in `src/root.zig`):

| Field | Meaning |
| --- | --- |
| `method` | `.GET`, `.POST`, `.PUT`, `.PATCH`, `.DELETE`. |
| `path` | Literal segments and `{field}` parameters, each a whole segment. Must start with `/` and must not start with `/op/`, `/_agent/`, `/mcp`, `/.well-known/`, `/openapi.json` or `/llms.txt`. |
| `status` | Success status: default 200, or 204 when `Output` is `void`/empty struct. |
| `location` | Optional `Location` header template filled from `Output` fields (typically with 201). |
| `idempotency` | `.required` (default for ops with `idempotency = .key_required`) or `.optional`; see section 5. |

An op has at most one binding. Several routes for one op, if needed, can come later as
`.http = &.{ ... }`; one keeps the rules simple.

### Compile-time rules

Named like the existing ones and reported by `bifrost check --json`:

| Rule | Error when |
| --- | --- |
| `http-param-unknown-field` | A `{param}` is not a field of `Input`. |
| `http-param-type` | A path parameter's field is not a string, integer, bool or enum (a segment cannot carry an object). |
| `http-get-read-only` | `GET` (or `HEAD`) on an op with any effect other than `.read`. |
| `http-body-method` | `GET` or `DELETE` on an op whose `Input` has fields that are not path parameters and not query-able (scalars and optional scalars are query-able). |
| `http-reserved-path` | The path is under a reserved prefix (above). |
| `http-route-duplicate` | Two ops bind the same method and path shape (`/invoices/{a}` and `/invoices/{b}` are the same shape). This is checked where the op list is assembled (`bf.app(...)`/`host.App` init), because a single `op()` cannot see the others. |
| `http-location-unknown-field` | A `location` parameter is not a field of `Output`. |

## 4. Host: routing and input

`bifrost_host` changes, all in `src/host/root.zig` and `src/host/http.zig`:

1. `Request.Method` becomes `{ GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, other }`, and
   `toHost` maps them. Existing `/op` code still treats non-POST as 405.
2. `host.Route` gains `http: ?Binding = null`, where
   `Binding = struct { method, segments: []const Segment, status, location, key: KeyMode }`
   and `Segment = union(enum) { literal: []const u8, param: Param }`. Frameworks fill it
   (bifrost at comptime, galdr from the Roc descriptor).
3. `App.init` (or the first `handle`) builds a small match table from the bindings and
   rejects duplicate shapes (`http-route-duplicate` at runtime for galdr).
4. `route()` keeps its current order (`/mcp`, discovery, `/op/`) and tries the REST table
   just before the 404. Match: same method, same segment count, literals equal. A path
   that matches with a different method answers 405 with an `Allow` header.
5. **Input assembly.** The host builds the op's input JSON object from, in order:
   path parameters, then query parameters, then the JSON body's members (for methods
   with a body). A member given twice (e.g. a path parameter repeated in the body with a
   different value) is 400 `invalid_input` with its pointer. Path and query values are
   strings on the wire; the host converts them using the op's input schema (integer,
   boolean, enum string). Query keys reserved by the host (`mode`) are never passed to
   the op. The result goes into the same decoder, so unknown fields are still rejected
   and `checks` still run.
6. From here the call is exactly `runAs(arena, route, mode, body, key, trace, caller)`:
   same store transaction, effects, approvals, jobs, budget and trace. The trace records
   the method and path as well as the assembled input, so `replayTrace` is unchanged.

## 5. Idempotency for ordinary clients

Ordinary clients rarely send `Idempotency-Key`. Two modes:

- `.required` (default for writes): as today, 428 without a key.
- `.optional`: with a key, the call replays as today. Without one, the host makes a
  one-shot key from the trace id, so derived ids stay unique and the call runs once;
  a retry without a key is a new call. The binding opts in explicitly.

Ops with `money` or `irreversible` effects cannot use `.optional`
(rule `http-idempotency-gated`): they keep needing a key and still wait for approval.

## 6. Responses

REST routes answer in plain REST style, not the envelope:

| Outcome | Status | Body |
| --- | --- | --- |
| Success | binding `status` (200/201/204) | `Output` as JSON (no `data`/`meta` wrapper); `next_cursor` moves to a `Link: <...>; rel="next"` header and stays in the body. |
| Domain or framework error | the problem's status (404, 409, 400, 428, 429, ...) | `application/problem+json`: `type`, `title`, `status`, `detail`, `code`, `next`, `path`; no envelope. |
| Plan (`?mode=plan`) | 200 | `{ "effects": [...], "commit": "<token>" }`; commit stays at `POST /op/{name}/commit`. |
| Approval required | 202 | the approval object, with `Location` set to its URL. |
| Job started | 202 | the job object, with `Location` set to `/_agent/jobs/{id}`. |
| Replay | as the original | as the original, plus `Idempotent-Replayed: true`. |

Every REST response carries `X-Trace-Id` (and `Link: </_agent/trace/{id}>; rel="trace"`),
so a trace is still one header away. Untrusted output keeps its `{"untrusted": ...}`
wrapper; callers that are not agents can ignore it, and it stays visible in the schema.

To support this, `host.Response` gains `headers: []const Header = &.{}` (name/value
pairs the transport copies verbatim) and `http.zig` writes them. The envelope shaping
(`shape`) gets a REST counterpart that unwraps the stored envelope, so idempotency rows
keep storing one format and both front doors can replay the same call.

## 7. Discovery and tooling

- **OpenAPI** (`src/contract.zig`): each binding adds a path item with `parameters`
  (path and query, from the input schema), `requestBody` for the remaining members, and
  responses for the success status and every declared error's status. `/op/*` paths stay.
- **Descriptors** (`/_agent/ops/{name}`) gain an optional `http: {method, path}` member;
  agents may ignore it. MCP, llms.txt and the agent card do not change.
- **`bifrost contract diff`**: changing or removing a binding is breaking (needs
  `.breaking`); adding one is not.
- **`bifrost new op <name> --http "GET /things/{id}"`** scaffolds the binding and a test.
- **Testing**: `Harness.request(method, path, .{ .body, .key, .query })` returns status,
  headers and body, on `host.Sim` like the rest.
- Generated app `AGENTS.md` lists the bindings.

## 8. Implementation plan

Small commits, each with `just check && just test` green:

1. `Method` widened, `Response.headers`, transport writes them (no behaviour change).
2. `host.Route.http`, match table, 405 with `Allow`, duplicate check; host tests.
3. Input assembly and type conversion; host tests for each conflict and conversion.
4. REST response shaping, `X-Trace-Id`, `Location`, `Link`; replay across both doors.
5. `bf.Http` in `op()`, compile-time rules, wiring into `host.Route`; `bifrost check`
   rule fixtures.
6. `.optional` idempotency and `http-idempotency-gated`.
7. OpenAPI, descriptor `http`, `contract diff`, `new op --http`, `Harness.request`.
8. Example: bind `invoice.get`, `invoice.list`, `invoice.create`, `invoice.delete`;
   a Hurl file `tests/rest.hurl` run by `just test`; `just conformance` still passes.
9. `docs/DECISIONS.md` entry, README section, version 0.5.0.

## 9. Later (needs its own design)

- **Raw handlers** (`bf.raw`): request in, response out, for webhooks, HTML and uploads.
  They break "handlers never touch I/O", so they would live outside `ops/`, be flagged
  by the linter, never be MCP tools and record a reduced trace.
- **Auth**: `caller_of` already decides who a caller is; a sibling `authorize` hook could
  refuse with 401/403 before the op runs.
- **CORS** for browser clients, `ETag`/conditional requests on read ops, content
  negotiation beyond JSON.

## 10. Open questions

1. Should `?mode=plan` exist on REST routes at all, or stay agent-only?
2. Should a REST success body for list ops be the bare array or the `Output` object?
   (Proposed: the `Output` object, so pagination and fields stay one shape.)
3. Do we need several routes per op in the first version?
