# The Garden server on bifrost

`examples/garden` replicates the multiplayer server of the Garden game
(aoprisan/garden, `server/`, Rust with axum, rusqlite and a WebSocket) on bifrost: the
same `/v1` paths, bodies and `{"error": msg}` answers, so the game can point at either.
It is the proof that bifrost 0.7.0 covers an ordinary app backend
(`docs/rest-bindings.md` section 9).

```
just garden            # builds, serves on :8787, runs tests/garden_live.py (WebSocket)
just garden std_io     # the same on the std.Io transport
garden call demo.load @demo-gardens.json   # the Rust server's `demos <file>`
```

Environment as the Rust server reads it: `GARDEN_DB`, `GARDEN_PORT` (8787),
`GARDEN_ORIGINS` (CORS, comma-separated).

## Routes

| Route | Op | Notes |
| --- | --- | --- |
| `GET /v1/health` | `garden.health` | `online` from presence |
| `POST /v1/gardeners` | `gardener.register` | issues the token; country from `cf-ipcountry` or the address (GeoIP service); mints the friend code |
| `GET /v1/me`, `PATCH /v1/me` | `gardener.me`, `gardener.update` | PATCH members are `bf.Maybe` |
| `GET /v1/market`, `POST /v1/offers`, `POST /v1/offers/{id}/buy`, `DELETE /v1/offers/{id}` | `market.list`, `offer.post`, `offer.buy`, `offer.withdraw` | market changes broadcast `{"type":"market"}`; a sale tells the seller `{"type":"inbox"}` |
| `GET /v1/inbox`, `POST /v1/inbox/ack` | `inbox.get`, `inbox.ack` | sales, expired, purchases, swaps, taken, gifts, presents |
| `GET /v1/live?token=` | (host) | `ServeOptions.live`: hello, online, pings every 25 s |
| `GET /v1/countries` | `countries.list` | active = seen in 30 days (`ctx.lastSeen`) |
| `GET /v1/swaps`, `/v1/swaps/mine`, `POST /v1/swaps`, `DELETE /v1/swaps/{id}`, `POST /v1/swaps/{id}/take` | `swaps.list`, `swaps.mine`, `swap.post`, `swap.cancel`, `swap.take` | three open each; taken exactly once |
| `GET /v1/friends`, `POST /v1/friends/accept`, `DELETE /v1/friends/{id}` | `friends.get`, `friend.accept`, `friend.remove` | both ways, five at most |
| `GET /v1/best`, `PUT /v1/garden`, `GET /v1/gardens/{id}` | `gardens.best`, `garden.put`, `garden.visit` | the garden is a `bf.Json` body (`.body = .{ .value = "garden" }`) |
| `POST /v1/checkin` | `garden.checkin` | a gift at each friend's tree, once a day |
| `POST /v1/gifts` | `gift.send` | idempotent by purchase id; ten a day |
| `POST /v1/identify` | `plant.identify` | raw body, 6 MiB; rationed per gardener, per address and per server; 502 when Pl@ntNet fails |

## Where it differs from the Rust server

- Tokens are 64 hex characters (Rust: 48), issued by the host and stored hashed.
- Offer and swap ids derive from the request (bifrost's ids), not random base-36.
- The friend code is minted at registration: a GET may not write, and Rust minted it on
  the first `GET /v1/friends`.
- Optional members are sent as `null` where Rust leaves some out.
- Offers past their time are reported expired when read, rather than swept on writes.
- GeoIP and Pl@ntNet are fakes (`services.zig`); a deployment supplies real ones in
  `bf.externals(...)`. A raw body reaches the handler base64-encoded.
- `demos <file>` is the admin op `demo.load`, run with `garden call`.
