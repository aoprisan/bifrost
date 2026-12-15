@AGENTS.md

## Claude Code specifics

- Work in the loop described in AGENTS.md: edit, `just check`, `just test`, fix. Never
  report a milestone done while either command fails.
- Use the task list for the current milestone; tick items as tests go green.
- When a toolchain API differs from what AGENTS.md or the skeleton assumes, trust the
  compiler and the official docs, fix the code, and note the change in `docs/DECISIONS.md`.
- Keep commits small: one operation, one rule or one fix per commit.
