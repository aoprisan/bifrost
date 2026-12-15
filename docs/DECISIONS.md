# Decisions

Record every deviation from `docs/agent-contract.md` and every toolchain or API choice
here, newest first, one short entry each: date, decision, why.

- 2026-12-15: Target Zig 0.17.1 instead of 0.16.0, before any public API shipped. 0.17
  keeps `std.Io` and `std.process.Init`, and http.zig master targets it (its 0.16 branch
  is frozen). Port: `@typeInfo` structs/enums now expose `field_names`/`field_types`/
  `field_attrs` slices and functions `param_types` instead of `fields`/`params`.
- 2026-12-15: Target Zig 0.16.0 (`std.Io`, `std.process.Init` main) so norn's simulated
  `Io` can drive the server. (Superseded by 0.17.1, above.)
- 2026-12-15: Contract violations in op declarations are compile errors that name a rule
  (`rule idempotency-required`), so author agents can map them to fixes.
