# Benchmark

`just bench [httpz|std_io] [seconds]` builds `bench/main.zig` in ReleaseSafe, starts it on a
fresh database with 1,000 items and sends it load from `bench/load.py`.

- Requests are due at a fixed rate and latency counts from when each was due. A client that
  waits for its answer before it sends again would record a stall as one slow request.
- "Outside calls": one `item.ship` after another, each waiting a second
  (`BENCH_OUTSIDE_MS`) for a fake service. "A job": the same as a job, one started every
  second. Their own latency is not in the table.
- `BENCH_TRACE_WRITES=1` keeps traces of writes only; by default each read writes one too.

## Target

Written before the measurements it is compared with. One small server (4 virtual CPUs, a local
SSD) for an app with a few thousand people using it at once:

| | |
| --- | --- |
| Records | 100,000 of about 100 bytes, in one table with one index |
| Requests | 500 per second over up to 32 connections: 72% read one record, 18% read a page of 20 by the index, 10% write |
| Outside calls | up to 1 s each, one job at a time waiting for one |
| Jobs | one that reads the whole table, now and then |

| Latency | p50 | p99 | Maximum | Errors |
| --- | --- | --- | --- | --- |
| No job running, or one waiting for a service | 5 ms | 25 ms | 100 ms | 0 |
| While a job reads the whole table | 5 ms | 100 ms | 250 ms | 0 |

With 8 connections the same; with 1, 100 requests per second.

## 2026-12-22: outside calls and the store lock

One run of 5 s per row, client and server on the same machine (4 virtual CPUs, Xeon
2.3 GHz, Linux). The rates are far below the server's limit: this measures stalls, not
capacity.

Before, with the store lock held during outside calls (bifrost `f143b4c`):

| Transport | Workload | Connections | Due/s | Done/s | p50 ms | p95 | p99 | max | Errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| httpz | reads | 32 | 400 | 400 | 1.1 | 1.7 | 2.7 | 8.3 | 0 |
| httpz | reads, 10% writes | 32 | 400 | 400 | 1.1 | 1.6 | 2.7 | 7.4 | 0 |
| httpz | reads during outside calls | 1 | 200 | 162 | 3555.8 | 5699.5 | 5890.5 | 5933.2 | 0 |
| httpz | reads during outside calls | 8 | 200 | 166 | 3317.9 | 5475.2 | 5671.9 | 5761.3 | 0 |
| httpz | reads during outside calls | 32 | 200 | 165 | 3045.0 | 4936.9 | 5234.7 | 5448.7 | 0 |
| httpz | reads, 10% writes, outside calls | 32 | 200 | 165 | 3357.4 | 5537.8 | 5745.7 | 5881.3 | 0 |
| httpz | reads during a job | 32 | 200 | 192 | 514.6 | 955.6 | 994.8 | 1009.2 | 0 |
| std_io | reads | 32 | 400 | 400 | 1.1 | 1.7 | 2.5 | 6.9 | 0 |
| std_io | reads, 10% writes | 32 | 400 | 400 | 1.0 | 1.6 | 2.9 | 7.6 | 0 |
| std_io | reads during outside calls | 1 | 200 | 164 | 3519.7 | 5708.2 | 5903.4 | 5947.1 | 0 |
| std_io | reads during outside calls | 8 | 200 | 165 | 3363.2 | 5496.7 | 5692.4 | 5761.2 | 0 |
| std_io | reads during outside calls | 32 | 200 | 165 | 3211.0 | 5100.9 | 5315.7 | 5569.7 | 0 |
| std_io | reads, 10% writes, outside calls | 32 | 200 | 164 | 3066.4 | 5106.4 | 5320.0 | 5576.2 | 0 |
| std_io | reads during a job | 32 | 200 | 194 | 632.3 | 1609.4 | 1825.7 | 1980.5 | 0 |

After, with the lock released and claims held instead:

| Transport | Workload | Connections | Due/s | Done/s | p50 ms | p95 | p99 | max | Errors |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| httpz | reads | 32 | 400 | 400 | 1.0 | 1.6 | 2.4 | 5.9 | 0 |
| httpz | reads, 10% writes | 32 | 400 | 400 | 1.0 | 1.6 | 2.8 | 7.5 | 0 |
| httpz | reads during outside calls | 1 | 200 | 200 | 1.2 | 1.8 | 2.1 | 6.8 | 0 |
| httpz | reads during outside calls | 8 | 200 | 200 | 1.3 | 1.7 | 1.9 | 7.6 | 0 |
| httpz | reads during outside calls | 32 | 200 | 200 | 1.3 | 1.8 | 2.2 | 9.2 | 0 |
| httpz | reads, 10% writes, outside calls | 32 | 200 | 200 | 1.3 | 1.8 | 3.0 | 8.4 | 0 |
| httpz | reads during a job | 32 | 200 | 200 | 1.3 | 1.9 | 2.8 | 7.6 | 0 |
| std_io | reads | 32 | 400 | 400 | 1.1 | 1.6 | 2.2 | 8.4 | 0 |
| std_io | reads, 10% writes | 32 | 400 | 400 | 1.1 | 1.7 | 3.0 | 9.3 | 0 |
| std_io | reads during outside calls | 1 | 200 | 200 | 1.0 | 1.6 | 1.9 | 7.7 | 0 |
| std_io | reads during outside calls | 8 | 200 | 200 | 1.0 | 1.5 | 2.0 | 6.6 | 0 |
| std_io | reads during outside calls | 32 | 200 | 200 | 1.0 | 1.6 | 2.4 | 6.9 | 0 |
| std_io | reads, 10% writes, outside calls | 32 | 200 | 200 | 1.1 | 1.6 | 2.5 | 8.4 | 0 |
| std_io | reads during a job | 32 | 200 | 200 | 1.1 | 1.7 | 1.8 | 7.9 | 0 |

## 2026-12-22: waiting for the disk

`ServeOptions.durable_writes` on (the default) and off (`BENCH_NOT_DURABLE=1`), runs of 4 s on
the same machine, httpz, 32 connections, 400/s, reads with 10% writes. A write waits for the
disk once, a read never. This virtual disk syncs in 0.1 ms; the slow one is simulated with
`strace`, which adds 5 ms to each sync and some noise.

| Disk | Durable | p50 ms | p95 | p99 | max |
| --- | --- | --- | --- | --- | --- |
| 0.1 ms, first run | on | 1.1 | 1.7 | 2.2 | 5.1 |
| 0.1 ms, first run | off | 1.1 | 1.7 | 3.0 | 6.4 |
| 0.1 ms, second run | on | 1.1 | 1.8 | 2.5 | 3.7 |
| 0.1 ms, second run | off | 1.1 | 1.6 | 2.0 | 7.8 |
| 5 ms | on | 1.4 | 8.6 | 16.0 | 25.1 |
| 5 ms | off | 2.6 | 13.1 | 23.1 | 35.9 |

At this rate the setting makes no difference that rises above the noise. It does limit
writes per second: they run one at a time, so at most about 200 on a disk that takes 5 ms.

Not measured yet: the highest rate the server sustains, larger databases, lock wait and hold
times. Many outside calls at once: see
`docs/DECISIONS.md`, 2026-12-22, operating a server.
