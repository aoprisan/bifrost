# bifrost

An agent-native web framework for Zig 0.17.

- **Written by agents.** One file per operation, comptime-checked contracts, JSON
  diagnostics, and a generated `AGENTS.md` for your app.
- **Called by agents.** Every operation gets a JSON Schema, an MCP tool, an OpenAPI entry,
  an agent card skill, actionable errors and a plan-then-commit dry run, all derived at
  comptime from one declaration.
- **Deterministic.** All I/O goes through `std.Io`, so the whole server runs under
  [norn](https://github.com/aoprisan/norn)'s simulated `Io` and any production trace replays
  bit for bit.

```zig
pub const CreateInvoice = bf.op(.{
    .name = "invoice.create",
    .doc = "Create a draft invoice for an existing customer.",
    .effects = &.{.write},
    .idempotency = .key_required,
    .Input = struct { customer_id: []const u8, lines: []const Line, currency: Currency = .EUR },
    .Output = struct { invoice_id: []const u8, total_cents: u64 },
    .Errors = error{ CustomerNotFound, CurrencyMismatch },
});
```

bifrost implements [agent-contract](https://github.com/aoprisan/agent-contract) v0.1
(copy in `docs/agent-contract.md`).

## Modules

| Module | For |
| --- | --- |
| `bifrost` | The framework applications import. |
| `bifrost_host` | The shared host core (transport, store, idempotency, traces) also used by [galdr](https://github.com/aoprisan/galdr). |

## Status

Pre-alpha. The skeleton compiles toward the API above; see `AGENTS.md` for milestones.
