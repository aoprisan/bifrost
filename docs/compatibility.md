# Compatibility

What you can rely on when you move an app to a newer bifrost, or change an op that others
call. Before 1.0 this is what the project aims for and tests, not a guarantee.

## Your code

- **The `bifrost` module** (`bf.op`, `Ctx`, `bf.run`, `ServeOptions`, `bf.testing`) keeps its
  names and their meaning. New options have defaults. A change that needs an edit in apps gets
  an entry in the [changelog](../CHANGELOG.md) and a new minor version (0.9 to 0.10).
- A new compile-time rule can reject a declaration that was accepted before. The message names
  the rule and what to do.
- **`bifrost_host`** makes no such promise. galdr uses it, pinned to a commit.
- **Zig** is 0.17: CI builds with 0.17.0 and 0.17.1. Another Zig minor version comes with a
  bifrost minor version.

## Your callers

- The wire format is [agent-contract](agent-contract.md). `just conformance` runs its suite, at
  the revision pinned in the `justfile`, before each merge.
- Your own ops can still break callers. Commit `<app> contract` as a snapshot and compare in CI:

  ```bash
  ./zig-out/bin/bifrost contract diff contract.json new.json
  ```

  It exits 1 on a breaking change: an op, input or output member removed, a new required
  input, fewer accepted or more returned values, another type or a new effect, a job where there
  was an answer, a higher cost, a REST route changed. Set `.breaking = "why"` on the op to
  accept it, or pass `--allow-removal` for a removed op. Error codes that come or go are listed
  too, never as breaking.
- `next` hints, error titles and `detail` texts, `/llms.txt` and the generated `AGENTS.md` are
  for reading. Their words can change in any version; error `code`s are part of the contract.

## Your data

- A newer version opens a database of an older one. `just upgrade` tries it with v0.8.1, v0.9.0,
  v0.10.0, v0.11.0, v0.11.1 and v0.12.0: records, retries, plans, approvals, jobs and traces ([deployment.md](deployment.md)).
- Going back is not promised. Keep the backup from before the upgrade.
- Changing a record type is yours to handle: [migrations.md](migrations.md) says which changes
  need a migration.
- The SQLite tables are bifrost's own. Read records through ops, not with SQL.
- Recorded traces replay on the version that wrote them; a changed op may decide differently,
  which is what a replay shows.
