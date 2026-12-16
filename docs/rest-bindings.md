# REST bindings: plain HTTP routes into ops

Status: implemented in bifrost 0.6.0; accounts, CORS, body modes and the live channel (section 9) in 0.7.0 (`bifrost_host` and the framework). galdr uses
the same host code; its side is in galdr's `docs/rest-bindings.md`.

## 1. What it is

One app can also serve an ordinary HTTP API (`GET /invoices/{id}`, `POST /invoices`,
`DELETE /invoices/{id}`) for clients that are not agents: browsers, mobile apps, curl,
other services. They do not need the agent envelope or `POST /op/{name}`.

What stays true:

- **One declaration per operation.** A route is another way into an op, not a second
  handler. Schemas, checks, errors, effects and docs are written once.
- **Same guarantees.** Unknown-member rejection, idempotency, plan/commit, approvals,
  jobs, cost budgets, outside calls, money and traces work the same through a route.
  The call runs through the same `App.runAs` as `/op` and MCP.
- **The agent contract is untouched.** `/op/*`, `/mcp` and discovery answer exactly as
  before; the op descriptor stays the contract's closed object (no `http` member).
  `just conformance` passes on both transports. Routes are an extension beyond
  agent-contract (`docs/DECISIONS.md`).
- **Handlers still never touch I/O.** Nothing gives a handler the request or response.

Not covered (section 9): handlers that build their own responses (webhooks with
signatures, HTML, uploads, raw streaming), auth and CORS.

## 2. Declaring a route

An op gains an optional `.http`:

```zig
pub const Op = bf.op(.{
    .name = "invoice.get",
    .doc = "Read one invoice with its lines.",
    .effects = &.{.read},
    .Input = struct { invoice_id: []const u8 },
    .Output = Invoice,
    .Errors = error{InvoiceNotFound},
    .http = .{ .method = .GET, .path = "/invoices/{invoice_id}", .errors = .{ .InvoiceNotFound = 404 } },
});

pub const Op = bf.op(.{
    .name = "invoice.create",
    // ... as before ...
    .http = .{ .method = .POST, .path = "/invoices", .status = 201, .location = "/invoices/{invoice_id}" },
});
```

| Member | Meaning |
| --- | --- |
| `method` | `.GET`, `.POST`, `.PUT`, `.PATCH`, `.DELETE`. HEAD is served for GET routes; OPTIONS answers 204 with `Allow`. |
| `path` | Literal segments and `{field}` parameters, each a whole segment, each naming a scalar member of `Input`. |
| `status` | Success status: 200 (default), 201, 202 or 204. 204 is the default when `Output` is `void` or an empty struct, and sends no body. |
| `location` | `Location` header template filled from top-level `Output` members (typically with 201). |
| `idempotency` | `.required` (default) or `.optional`; section 5. Only matters for ops with `.idempotency = .key_required`. |
| `errors` | Per error name, the status instead of 422, e.g. `.{ .InvoiceNotFound = 404, .AlreadyIssued = 409 }`. |
| `body` | `.members` (default: the JSON body's members are input members), `.{ .value = "field" }` (the whole JSON body, any value, is that member) or `.{ .raw = "field" }` (the body's bytes, base64, into a string member). Section 9. |
| `max_body` | Largest body this route takes, in bytes (413 `payload_too_large` past it); default `ServeOptions.max_body`. |

An op has at most one route. `bifrost new op <name> --http "GET /things/{id}"`
scaffolds an op with its route, path fields and a route test.

### Rules

All are compile errors located at the op's `bf.op(...)` and reported by
`bifrost check --json` with a fix. The per-op rules are `host.rest.check`, which
allocates nothing, so bifrost runs it at comptime and galdr at startup.

| Rule | Error when |
| --- | --- |
| `http-path-syntax` | The path does not start with `/`, has an empty segment, `?`, `#` or `%`, a `{param}` that is not a whole segment, or a parameter used twice. |
| `http-reserved-path` | The first segment is `op`, `_agent`, `mcp`, `.well-known`, `openapi.json` or `llms.txt`. |
| `http-param-unknown-field` | A `{param}` is not a member of `Input`. |
| `http-param-type` | A path parameter is not a string, integer, number, bool or enum member (or `Input` is not a struct). |
| `http-get-read-only` | `GET` on an op with any effect but `.read`. |
| `http-body-method` | `GET` or `DELETE` on an op whose `Input` has an object or array member outside the path (it cannot travel in the query). |
| `http-reserved-field` | `GET` or `DELETE` on an op whose `Input` has a member `mode` or `fields` outside the path (the host keeps those query parameters). |
| `http-status` | `status` is not 200, 201, 202 or 204. |
| `http-location-unknown-field` | A `location` parameter is not a top-level `Output` member. |
| `http-idempotency-gated` | `.idempotency = .optional` on an op with `money` or `irreversible` effects. |
| `http-error-unknown` | `errors` names an error not in `Errors`. |
| `http-error-status` | An `errors` status is outside 400 to 599. |
| `http-route-duplicate` | Two ops bind the same method and path shape (`/invoices/{a}` and `/invoices/{b}` are one shape). Checked where the table is built (`bf.routes`; galdr at startup) with `host.rest.duplicate`. |

## 3. Host: routing and input (`src/host/rest.zig`, `App.handle`)

- `Request.Method` is `{ GET, HEAD, POST, PUT, PATCH, DELETE, OPTIONS, other }`; both
  transports (`http.zig`, `io_http.zig`) map them. `/op` and `/mcp` still answer 405 to
  anything but POST.
- `host.Route.http: ?rest.Binding`. bifrost fills it at comptime; galdr from the
  descriptor at startup.
- `App.handle` keeps its order (`/mcp`, discovery GETs, `/op/`) and tries the routes
  just before the 404. A path bound only to other methods answers 405 with `Allow`.
  When two shapes fit (`/invoices/search` and `/invoices/{id}`), the one with more
  literal segments wins. Paths no route binds keep the agent 404.
- **Input assembly** (`rest.assemble`): path parameters (percent-decoded), then query
  parameters, then the members of the JSON body, into one JSON object. Strings convert
  by the member's type (`Binding.fields`: integer, number, boolean, else string). The
  host's own query parameters (`mode`, `fields`) are never passed to the op. 400
  `invalid_input` with the member's pointer for: a value that does not convert; a member
  given twice with different values; a body that is not a JSON object; any body on GET
  or DELETE. Unknown members pass through to the op's decoder, which rejects them as at
  `/op` (so `?colour=red` is 400 with path `/colour`), and `checks` run as usual.
- The call is `runAs(arena, route, mode, input, key, trace, caller)`. Its trace records
  the assembled input and `http: {method, path}`, so replay is unchanged.

## 4. Responses (`rest.respond`)

The stored response is always the envelope (idempotency rows keep one format); a route
reshapes it on the way out, so a call made at `/op` replays at the route and back.

| Outcome | Status | Body |
| --- | --- | --- |
| Success | the binding's `status` | The output itself. A list's `next_cursor` is back in the body and also in `Link: <…?cursor=…>; rel="next"`. `Location` from the template. 204 sends nothing. |
| Plan (`?mode=plan`) | 200 | `{data, effects, commit_token, expires_at, commit}`; `commit` is `/op/{name}/commit`, where the plan is applied. |
| Approval required / job started | 202 | `{code, title, detail, approval \| job}`, with `Location` set to that URL. |
| Any problem | the problem's status; a domain error the binding maps gets its status instead of 422 | `application/problem+json`: `type`, `title`, `status`, `detail`, `code`, `path`, `retryable`, `next`, `retry_after`, `trace`. 429 also sends `Retry-After`. |
| Replay | as the original | as the original, plus `Idempotent-Replayed: true`. |

Every answer carries `X-Trace-Id` and `Link: </_agent/trace/{id}>; rel="trace"`. Cost
goes in `X-Cost-Units` / `X-Cost-Remaining`, truncation (`X-Agent-Budget`, `?fields`)
in `X-Truncated: true`. Untrusted output keeps its `{"untrusted": …}` wrapper.
`host.Response.headers` carries the extra headers; the transports write them verbatim.

## 5. Idempotency for ordinary clients

- `.required` (default): as at `/op`, 428 without a key on a `key_required` op.
- `.optional`: with a key, the call replays as usual. Without one, the host uses the
  call's trace id as the key: ids stay derived and unique, the call runs once, and a
  retry without a key is a new call. Not allowed on gated ops
  (`http-idempotency-gated`); ops with outside calls may use it, and each keyless call
  then makes its own outside call.

## 5a. Testing

- `Harness.request(method, "/path?query", .{ .body, .key })` returns status, headers,
  content type and body on `host.Sim`; `RestReply.json()`, `.header(name)` and
  `.errorCode()` read it.
- `tests/rest.hurl` covers the example's routes; `just rest [httpz|std_io]` runs it on
  a fresh server, and `just conformance` runs it after the contract suite.

## 6. Discovery and tooling

- **OpenAPI**: `host.rest.openapiPaths` adds a path item per route: path and query
  `parameters` from the input schema, a `requestBody` of the remaining members,
  the success status, 202 for gated and job ops, 400, 428, every domain error under
  its status, all as problem+json. Operation ids are `<op>_http`. `/op/*` paths stay.
- **Descriptors** do not change (the contract's descriptor is a closed object). The
  `<app> contract` snapshot entry gets `route: {method, path, status, errors}`.
- **`bifrost contract diff`**: `route_added` is safe; `route_removed` and
  `route_changed` (method, path, status or error statuses) are breaking.
- **llms.txt** says `Also served as GET /invoices/{invoice_id}` per bound op; the
  generated app `AGENTS.md` has an HTTP route column and a rule for `.http`.

## 7. What changed against the first proposal

The first draft of this design predates the std.Io transport, money, the 0.5.0
descriptor shape and galdr's own discovery code. Re-evaluated against them:

- The descriptor `http` member is gone: agent-contract v0.3.0 keeps descriptors closed.
  Routes are in OpenAPI and the contract snapshot instead.
- Domain errors are 422 at `/op`, so "the problem's status" would have made every REST
  error 422; `errors` maps codes to 404, 409 and so on.
- Two transports, not one: both map the methods and write `Response.headers`. The
  std.Io transport no longer reads a body the request does not declare (RFC 9112 6.3).
- `money` joins `irreversible` as gated, so `.optional` keys are refused for both.
- Conversion needs each member's type at runtime: `Binding.fields` carries it, so the
  host does not parse schemas per request and galdr can fill it from its descriptor.
- The rules run once, in `host.rest.check`, so bifrost's compile errors and galdr's
  startup problems say the same thing.
- Open questions answered: plan mode works on routes (its commit stays at
  `/op/{name}/commit`); a list answers the output object; one route per op.

## 8. Later (needs its own design)

- **Raw handlers** (`bf.raw`): request in, response out, for webhooks, HTML and
  uploads. They break "handlers never touch I/O", so they would live outside `ops/`,
  be flagged by the linter, never be MCP tools and record a reduced trace.
- `ETag`/conditional requests on read ops, content negotiation beyond JSON, several
  routes per op, roles or scopes on top of `.auth` (section 9).

## 9. Backends for apps (0.7.0)

What an ordinary app backend needs besides routes, all declared on the op or in
`ServeOptions`, all on both transports, and all proved by `examples/garden` (a port of a
game's Rust/axum server, `docs/garden-port.md`).

| Need | Declare | The handler sees |
| --- | --- | --- |
| Accounts | `ctx.issueCredential(subject)` returns a 64-hex bearer token (stored hashed); `ctx.revokeCredentials(subject)` | |
| Signed-in callers | `.auth = .required` (401 without a valid `Authorization: Bearer`) or `.optional` | `ctx.caller()`: the subject |
| Where a call came from | `.context = .{ .request = true }`, `ServeOptions.context_headers`, `trusted_proxies` | `ctx.request()`: peer, `client_ip` (from `X-Forwarded-For` behind a trusted proxy), `proxied`, the listed headers |
| Who is around | `.context = .{ .presence = true }` | `ctx.request().online` (live connections), `active_day` |
| The clock | | `ctx.now()`: recorded, the same on replay |
| Codes nobody guesses | | `ctx.randomCode(len, alphabet)` (recorded) |
| When someone was last here | | `ctx.lastSeen(subject)` |
| Lookups by a member | | `ctx.find(T, "field", value, limit)`, `ctx.insertAs(T, id, value)` (client-chosen ids, `error.Conflict`) |
| Errors with a message | `.http.errors` statuses | `return ctx.fail(error.Full, "three swaps are open")`: problem+json with `detail`, and `"error"` (detail, else title) for clients that read `{"error": msg}` |
| Free-form JSON | `bf.Json` members (schema `{}`), `bf.Maybe(T)` (absent, null or a value, for PATCH) | |
| Bodies that are one value or bytes | `.http.body = .{ .value = "doc" }` / `.{ .raw = "photo" }`, `.http.max_body` | the value / base64 text |
| Browsers | `ServeOptions.cors = .{ .origins = &.{"https://app.example"} }` | preflights answered 204 before routing |
| Push | `ServeOptions.live = .{ .path = "/v1/live", .presence = true, .auth = true }` | `ctx.notify(subject_or_null, message)`: sent after commit to that subject's sockets (null: everyone) |
| Clients without keys | `.http.idempotency = .optional` on `key_required` ops | |
| Operator commands | `bf.runWith(init, ops, admin_ops, options)` | `<app> call NAME @FILE [--as SUBJECT]` runs admin ops, never served |

Everything above is recorded in traces and replays: issued tokens show as
`<credential>`, notices as `live.notify` calls, random codes as `random.bytes`, the
clock as the trace's time. The live channel speaks plain WebSocket text frames: with
`presence` a new socket gets `{"type":"hello","online":n}` and every socket
`{"type":"online","online":n}`; the server pings every `ping_ns` (25 s).
