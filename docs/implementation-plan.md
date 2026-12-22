# Bifrost implementation plan

Starting at v0.9.0, make recovery after interruption correct, settle who can read what, establish which workloads a single Bifrost server can support, and document how to operate it safely. Keep the public API and wire contract stable throughout. This plan proposes work and makes no release commitment.

Correctness comes before measurement: a throughput figure is of little use while a restart can lose or repeat work.

## 1. Set the baseline and the target

- [ ] Write down the intended workload before measuring anything: request mix, arrival rate, dataset size, the longest outside call, and the acceptable latency (p50, p99 and maximum) with and without a job running.
- [ ] Run the verification suite below from a clean checkout of v0.9.0. Record the commit, tool versions and results.
- [ ] Compare [the local contract](agent-contract.md) with the exact upstream revision pinned in [the justfile](../justfile). Verify the contents before updating the v0.1 heading, and update galdr's copy with it. Document intentional differences in [DECISIONS.md](DECISIONS.md).

**Exit when** the workload and its targets are committed and the suite passes on the baseline.

Useful, and blocking nothing: a read-only `just doctor` recipe and a contributor setup section in the README, reporting installed versions and missing tools against CI's Zig 0.17.1 and Hurl 8.1.0.

## 2. Prove recovery on disk

Use disposable databases and fake outside services. Stop real processes; do not only simulate it in one.

- [x] A job started by a commit finishes after a restart, whether it stopped after its outside call or after its writes. It used to end as 410 `plan_expired` ([DECISIONS.md](DECISIONS.md), 2026-12-22).
- [ ] Limit how often a job is started. [`nextJob`](../src/host/store.zig) picks the oldest `running` job first, so a job that stops the process runs again at every start and the jobs behind it never run. Count attempts, mark the job `failed` past a limit, and test that the next job runs.
- [ ] Interrupt a process before and after a fake service acknowledges a request, for each path: a live call, a commit, a job, a job started by a commit, and an approval. Record the key the service saw and the effects after restart. Document where deduplication depends on the provider.
- [ ] Decide what a power loss may cost. The store uses WAL with `synchronous = NORMAL`; killing a process does not exercise what that setting risks. Check SQLite's documentation, then keep the setting and document it, or offer `FULL` and include its cost in step 4.
- [x] Bound the growth of the store. A retry key is honoured for `ServeOptions.retry_window_ns` (30 days), and jobs and approvals are kept as long; expired plans and budget windows go after a day ([DECISIONS.md](DECISIONS.md), 2026-12-22).
- [ ] Test an approval from the CLI while the server is writing. `<app> approvals approve` runs the call in its own process, and an outside call longer than the 5 s busy timeout may make the server's writes fail.
- [ ] Create fixtures with v0.8.1 and v0.9.0 holding durable records, retry keys, plans, approvals and jobs. Reopen them with the candidate build and verify repeated startup preserves state.
- [ ] Rehearse a stopped-server backup, restore and rollback. Verify record versions, replayed responses, pending work and the expected loss of memory-only records.

**Exit when** automated restart tests pass for every path above and a contributor can recover the fixtures using the written procedure. A completed effect reported as failed is a bug to fix, not an outcome to document.

## 3. Verify access boundaries

Run alongside step 2.

- [x] Traces, jobs and approvals of a call made with a credential are readable by the same subject only; the rest stay readable by whoever has the id ([DECISIONS.md](DECISIONS.md), 2026-12-22).
- [ ] Map which callers can invoke operations, inspect traces and jobs, subscribe to live topics and read embedded site files (`ServeOptions.site`). Cover REST, MCP, native operations and operator-only commands. Distinguish framework guarantees from application responsibilities.
- [ ] Add tests with two identities and an anonymous caller for documented restrictions. Check rejected requests for unintended writes, outside calls and disclosure of credentials in responses or traces.
- [ ] Exercise allowed and denied origins and request size limits on both transports. Review any proposed HTTP change against the pinned contract before implementation.

**Exit when** every documented restriction has a passing test and deployment guidance explains which endpoints require operator controls.

## 4. Measure contention before changing concurrency

[Store](../src/host/store.zig) holds one mutex across a handler's transaction. It used to hold it during outside calls too; [the benchmark](bench.md) showed that one slow service stopped every other request, so a call now releases it and holds claims on its records instead ([DECISIONS.md](DECISIONS.md), 2026-12-22).

- [x] Add `just bench` with a repeatable fixture, a fresh SQLite database and a controlled slow outside service. Use both transports in ReleaseSafe mode.
- [x] Send requests at a fixed arrival rate and count latency from when each was due. A client that waits for its answer before sending again records one slow sample per stall, so percentiles hide it.
- [ ] Run reads, mixed reads and writes, and reads during a slow job at 1, 8 and 32 concurrent connections. Repeat with `ServeOptions.trace` at `.all` (the default, where every read also writes a trace) and `.writes`. Measure job polling separately. Use unique keys for writes and a separate retry workload.
- [ ] Record hardware, dataset size, warm-up, duration, requests per second, p50/p95/p99 and maximum latency and errors across three runs, and latency within the job's window on its own. Measure lock wait and hold time separately using injected `std.Io` clocks. Keep instrumentation opt-in.

**Exit when** the results identify the limiting resource and say whether each target from step 1 is met. If one is missed, propose the smallest change in a separate decision record. Require before-and-after results, stable replay, stale-plan rejection and one committed write per retry key.

## 5. Publish operating guidance

- [ ] Combine steps 2–4 into a single-server deployment guide covering capacity, endpoint exposure, retention, durability, graceful shutdown, backup and recovery.
- [ ] Document compatibility expectations for Zig declarations, generated contracts and stored data. Run the README walkthrough in a fresh app and verify generated guidance and contract snapshots.
- [ ] Pin the candidate in galdr, which runs on the same `bifrost_host`, and pass its `just check` and `just test`.

**Exit when** the walkthrough, the verification suite and galdr's tests pass on the release candidate and the release notes list measured limits and unresolved risks.

## Verification suite

Run `just check && just test` after each change. Before merging a phase, run the remaining checks from the repository root.

```sh
just test-sim && just test-norn
just drift && just contract-diff
just conformance && just conformance std_io
```

`just conformance` also runs `just garden` and `just quotes` on the same transport. Keep benchmark results separate from deterministic correctness tests.
