# Decisions

Record every deviation from `docs/agent-contract.md` and every toolchain or API choice
here, newest first, one short entry each: date, decision, why.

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
