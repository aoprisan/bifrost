# Bifrost implementation plan

Starting at v0.8.1, establish which workloads a single Bifrost server can support, verify recovery after interruption, and document how to operate it safely. Keep the public API and wire contract stable throughout. This plan proposes work and makes no release commitment.

## 1. Reproduce the baseline

- [ ] Add a read-only `just doctor` recipe and a contributor setup section in the README. Report installed versions and missing tools. Match CI's Zig 0.17.1 and Hurl 8.1.0 reference environment and retain the Zig 0.17.0 compatibility job.
- [ ] Compare [the local contract](agent-contract.md) with the exact upstream revision pinned in [the justfile](../justfile). Verify the contents before updating the v0.1 heading. Record the source revision and document intentional differences in [DECISIONS.md](DECISIONS.md).
- [ ] Run the verification suite below from a clean checkout. Record the commit, tool versions and results.

**Exit when** a contributor can reproduce CI locally and identify the specification governing a failing request.

## 2. Measure contention before changing concurrency

[Store](../src/host/store.zig) holds one mutex across a handler's transaction. Running jobs retain it while a separate progress board serves polls. Measure the effect on unrelated requests.

- [ ] Add `just bench` with a repeatable fixture, a fresh SQLite database and a controlled slow external service. Use both transports in ReleaseSafe mode.
- [ ] Run reads, mixed reads and writes, and reads during a slow job at 1, 8 and 32 concurrent clients. Measure job polling separately. Use unique keys for writes and a separate retry workload.
- [ ] Record hardware, dataset size, warm-up, duration, requests per second, p50/p95/p99 latency and errors across three runs. Measure lock wait and hold time separately using injected `std.Io` clocks. Keep instrumentation opt-in.

**Exit when** the results identify the limiting resource and document an acceptable latency and throughput target for the intended workload. If measured contention misses that target, propose the smallest change in a separate decision record. Require before-and-after results, stable replay, stale-plan rejection and one committed write per retry key.

## 3. Verify access boundaries

Run alongside step 2 after the baseline passes.

- [ ] Map which callers can invoke operations, inspect traces and jobs, and subscribe to live topics. Cover REST, MCP, native operations and operator-only commands. Distinguish framework guarantees from application responsibilities.
- [ ] Add tests with two identities and an anonymous caller for documented restrictions. Check rejected requests for unintended writes, external calls and disclosure of credentials in responses or traces.
- [ ] Exercise allowed and denied origins and request size limits on both transports. Review any proposed HTTP change against the pinned contract before implementation.

**Exit when** every documented restriction has a passing test and deployment guidance explains which endpoints require operator controls.

## 4. Prove recovery on disk

Start after step 1. Use disposable databases and fake external services.

- [ ] Create a v0.8.1 fixture with durable records, retry keys, plans, approvals and jobs. Reopen it with the candidate build and verify repeated startup preserves state.
- [ ] Interrupt a worker before and after a fake service acknowledges a request. Record the retry key and observed effects after restart. Document where deduplication depends on the provider.
- [ ] Rehearse a stopped-server backup, restore and rollback. Verify record versions, replayed responses, pending work and the expected loss of memory-only records.

**Exit when** automated restart tests pass and a contributor can recover the fixture using the written procedure. Document any outcome requiring manual reconciliation.

## 5. Publish operating guidance

- [ ] Combine steps 2–4 into a single-server deployment guide covering capacity, endpoint exposure, trace retention, graceful shutdown, backup and recovery.
- [ ] Document compatibility expectations for Zig declarations, generated contracts and stored data. Run the README walkthrough in a fresh app and verify generated guidance and contract snapshots.

**Exit when** the walkthrough and verification suite pass on the release candidate and the release notes list measured limits and unresolved risks.

## Verification suite

Run `just check && just test` after each change. Before merging a phase, run the remaining checks from the repository root.

```sh
just test-sim && just test-norn
just drift && just contract-diff
just conformance && just conformance std_io
```

For live channel or shutdown changes, also run `just garden` and `just quotes` with each transport. Keep benchmark results separate from deterministic correctness tests.
