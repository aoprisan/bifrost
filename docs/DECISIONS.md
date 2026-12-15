# Decisions

Record every deviation from `docs/agent-contract.md` and every toolchain or API choice
here, newest first, one short entry each: date, decision, why.

- 2026-12-15: Target Zig 0.16.0 (`std.Io`, `std.process.Init` main) so norn's simulated
  `Io` can drive the server. Zig 0.17 exists; revisit after M3.
- 2026-12-15: Contract violations in op declarations are compile errors that name a rule
  (`rule idempotency-required`), so author agents can map them to fixes.
