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

## 2026-12-22: the target workload and the limits

`just bench-matrix`: 100,000 records, 0.5 s of warm-up, then three runs of 2 s per row (median;
the highest maximum; the sum of errors). Client and server share the machine above, so the
highest rates are lower bounds. "Lock busy" is the share of time some call held the store
lock, "Server CPU" is of one processor. "p99 during a job" counts only requests due while the
job ran, and gives how long it took from request to answer.

**Against the target**

- No job, or one that waits for a service: **met**. p99 is at most 7 ms and the maximum 28 ms.
- While a job reads the whole table: **p99 narrowly missed**, 102 to 118 ms against 100 ms; the
  maximum is within its target. It was about twice that, because the call's trace, with every
  record it read, was written out under the lock. That now happens after the call lets go of it:

| Transport | Connections | p99 before | after | Maximum before | after |
| --- | --- | --- | --- | --- | --- |
| httpz | 1 | 212.8 | 103.2 | 215.4 | 116.6 |
| httpz | 8 | 221.0 | 111.6 | 233.8 | 117.1 |
| httpz | 32 | 206.7 | 102.8 | 237.1 | 128.9 |
| std_io | 1 | 181.4 | 112.1 | 209.1 | 127.1 |
| std_io | 8 | 193.5 | 104.5 | 218.4 | 111.2 |
| std_io | 32 | 195.7 | 112.2 | 221.9 | 121.4 |

What is left is the read itself, about 1 µs per record, during which nobody else is served.

**The limit is the store lock**, busy 80 to 90% of the time at full load. Requests per second
with 32 connections, by `ServeOptions.trace`:

| Requests | `.all`, httpz | `.all`, std_io | `.writes`, httpz | `.writes`, std_io |
| --- | --- | --- | --- | --- |
| one record | 5420 | 5510 | 11280 | 24080 |
| reads | 4206 | 4950 | 10686 | 16720 |
| reads, 10% writes | 3561 | 4359 | 9214 | 9279 |
| writes | 2046 | 2150 | 2271 | 2316 |

Runs of the versions before and after the change, by turns, with 20,000 records: reads and the
mix gained 13% (medians of four), writes kept their rate, and their p99 at full load rose from
25 to 34 ms, because a call now takes the lock twice.

**Rare stalls.** In runs made only of table-reading jobs on a new copy of the database, about
one in four had a p99 of 200 to 400 ms, before and after the change, and none of five with
`.trace = .writes`. The trace of such a job is about 19 MB, and saving it needs the lock. The
three-run table does not show them.

httpz, after the change:

| Traces | Workload | Connections | Due/s | Done/s | p50 ms | p95 | p99 | max | Errors | Lock wait ms | Lock hold ms | Lock busy | Server CPU | p99 during a job, its ms |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| all | reads | 1 | 100 | 100 | 1.8 | 2.7 | 3.0 | 26.0 | 0 | 0.00 | 0.10 | 2% | 4% |  |
| all | reads, 10% writes | 1 | 100 | 100 | 1.8 | 3.1 | 4.0 | 5.1 | 0 | 0.00 | 0.13 | 3% | 5% |  |
| all | the same, a job waits for a service | 1 | 100 | 100 | 1.7 | 2.7 | 3.6 | 5.0 | 0 | 0.00 | 0.10 | 2% | 4% |  |
| all | the same, a job reads the table | 1 | 100 | 100 | 2.1 | 67.4 | 93.6 | 116.6 | 0 | 2.01 | 1.17 | 24% | 29% | 103.2, job 218 |
| all | reads | 8 | 500 | 500 | 1.2 | 1.8 | 4.4 | 8.8 | 0 | 0.03 | 0.10 | 10% | 16% |  |
| all | reads, 10% writes | 8 | 500 | 500 | 1.3 | 2.1 | 4.0 | 28.0 | 0 | 0.02 | 0.13 | 13% | 18% |  |
| all | the same, a job waits for a service | 8 | 500 | 500 | 1.2 | 1.9 | 6.0 | 18.2 | 0 | 0.05 | 0.11 | 11% | 18% |  |
| all | the same, a job reads the table | 8 | 500 | 500 | 1.4 | 83.5 | 106.7 | 117.1 | 0 | 4.08 | 0.36 | 36% | 48% | 111.6, job 254 |
| all | reads | 32 | 500 | 500 | 1.2 | 1.7 | 4.9 | 8.4 | 0 | 0.04 | 0.10 | 10% | 15% |  |
| all | reads, 10% writes | 32 | 500 | 500 | 1.2 | 1.9 | 6.3 | 11.0 | 0 | 0.06 | 0.12 | 12% | 16% |  |
| all | the same, a job waits for a service | 32 | 500 | 500 | 1.2 | 2.3 | 6.5 | 13.7 | 0 | 0.08 | 0.12 | 12% | 17% |  |
| all | the same, a job reads the table | 32 | 500 | 500 | 1.4 | 67.7 | 91.2 | 128.9 | 0 | 9.27 | 0.33 | 33% | 43% | 102.8, job 239 |
| all | retries of writes | 32 | 500 | 500 | 1.2 | 1.8 | 5.0 | 11.3 | 0 | 0.05 | 0.09 | 9% | 13% |  |
| all | polls of a finished job | 32 | 500 | 500 | 1.0 | 1.5 | 2.1 | 5.6 | 0 | 0.00 | 0.00 | 0% | 7% |  |
| all | one record | 32 | full | 5420 | 5.0 | 13.1 | 17.7 | 29.9 | 0 | 2.61 | 0.07 | 80% | 118% |  |
| all | reads | 32 | full | 4206 | 6.6 | 16.4 | 21.7 | 44.9 | 0 | 3.54 | 0.10 | 82% | 125% |  |
| all | reads, 10% writes | 32 | full | 3561 | 8.4 | 17.8 | 23.5 | 42.7 | 0 | 4.31 | 0.12 | 83% | 117% |  |
| all | writes | 32 | full | 2046 | 14.0 | 32.4 | 41.8 | 90.0 | 0 | 8.74 | 0.22 | 89% | 86% |  |
| writes | reads | 1 | 100 | 100 | 1.6 | 2.5 | 2.8 | 3.9 | 0 | 0.00 | 0.10 | 1% | 3% |  |
| writes | reads, 10% writes | 1 | 100 | 100 | 1.7 | 2.8 | 3.6 | 5.4 | 0 | 0.00 | 0.17 | 2% | 3% |  |
| writes | the same, a job waits for a service | 1 | 100 | 100 | 1.7 | 2.6 | 3.9 | 20.1 | 0 | 0.01 | 0.12 | 1% | 4% |  |
| writes | the same, a job reads the table | 1 | 100 | 100 | 1.8 | 80.4 | 102.2 | 113.5 | 0 | 1.59 | 1.57 | 18% | 20% | 109.6, job 138 |
| writes | reads | 8 | 500 | 500 | 1.0 | 1.6 | 2.0 | 4.1 | 0 | 0.00 | 0.09 | 4% | 9% |  |
| writes | reads, 10% writes | 8 | 500 | 500 | 1.1 | 2.0 | 3.0 | 14.9 | 0 | 0.03 | 0.15 | 8% | 11% |  |
| writes | the same, a job waits for a service | 8 | 500 | 500 | 1.0 | 1.5 | 1.7 | 3.8 | 0 | 0.00 | 0.08 | 5% | 10% |  |
| writes | the same, a job reads the table | 8 | 500 | 500 | 1.1 | 74.0 | 105.3 | 120.8 | 0 | 2.52 | 0.37 | 21% | 26% | 110.9, job 138 |
| writes | reads | 32 | 500 | 500 | 1.0 | 1.5 | 1.8 | 8.2 | 0 | 0.00 | 0.08 | 4% | 8% |  |
| writes | reads, 10% writes | 32 | 500 | 500 | 1.0 | 1.4 | 2.2 | 4.7 | 0 | 0.00 | 0.08 | 4% | 9% |  |
| writes | the same, a job waits for a service | 32 | 500 | 500 | 1.0 | 1.5 | 2.7 | 14.6 | 0 | 0.00 | 0.09 | 5% | 10% |  |
| writes | the same, a job reads the table | 32 | 500 | 500 | 1.1 | 75.0 | 109.7 | 127.7 | 0 | 8.55 | 0.43 | 24% | 30% | 117.6, job 126 |
| writes | retries of writes | 32 | 500 | 500 | 1.0 | 1.6 | 3.1 | 7.7 | 0 | 0.01 | 0.06 | 6% | 11% |  |
| writes | polls of a finished job | 32 | 500 | 500 | 0.9 | 1.4 | 1.6 | 4.4 | 0 | 0.00 | 0.00 | 0% | 6% |  |
| writes | one record | 32 | full | 11280 | 2.8 | 5.7 | 7.9 | 16.5 | 0 | 1.33 | 0.05 | 63% | 247% |  |
| writes | reads | 32 | full | 10686 | 2.9 | 6.6 | 9.6 | 24.6 | 0 | 2.17 | 0.06 | 71% | 215% |  |
| writes | reads, 10% writes | 32 | full | 9214 | 3.0 | 8.4 | 12.2 | 28.8 | 0 | 2.84 | 0.08 | 81% | 134% |  |
| writes | writes | 32 | full | 2271 | 13.1 | 26.0 | 35.7 | 69.7 | 0 | 7.45 | 0.19 | 88% | 89% |  |

## 2026-12-22: reads beside other calls

The same workload after ops that only read got connections of their own (`readers`) and large
calls lost their replay record (`max_replay`); httpz, 3 runs of 3 s. The target holds with
room: while a job reads the whole table, p99 is 17 to 20 ms (it was 91 to 107), and about 2 ms
when reads leave no trace. Reads at full rate go from 4,206 to 5,218 per second, and from 10,686
to 13,350 without traces.

Writes only did not change: old and new servers, run in turns 16 times each, both made about
2,300 per second, and single runs from 1,660 to 2,700, as the disk allowed. At full rate
without traces, reads now take the processors that writes waited for: of the mix, p50 is 0.4 ms
and p99 44 ms (it was 12).

| Traces | Workload | Connections | Due/s | Done/s | p50 ms | p95 | p99 | max | Errors | Lock wait ms | Lock hold ms | Lock busy | Server CPU | p99 during a job, its ms |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| all | reads | 1 | 100 | 100 | 1.9 | 3.0 | 4.6 | 27.9 | 0 | 0.00 | 0.12 | 1% | 5% |  |
| all | reads, 10% writes | 1 | 100 | 100 | 1.9 | 3.1 | 3.8 | 5.2 | 0 | 0.00 | 0.18 | 2% | 5% |  |
| all | the same, a job waits for a service | 1 | 100 | 100 | 1.9 | 3.0 | 3.3 | 4.4 | 0 | 0.00 | 0.14 | 2% | 6% |  |
| all | the same, a job reads the table | 1 | 100 | 100 | 2.0 | 3.5 | 17.0 | 22.2 | 0 | 0.00 | 0.39 | 5% | 26% | 21.2, job 177 |
| all | reads | 8 | 500 | 500 | 1.2 | 1.8 | 4.7 | 9.6 | 0 | 0.00 | 0.11 | 6% | 17% |  |
| all | reads, 10% writes | 8 | 500 | 500 | 1.3 | 2.3 | 3.9 | 7.6 | 0 | 0.01 | 0.18 | 10% | 20% |  |
| all | the same, a job waits for a service | 8 | 500 | 500 | 1.3 | 2.0 | 5.0 | 8.3 | 0 | 0.04 | 0.15 | 8% | 19% |  |
| all | the same, a job reads the table | 8 | 500 | 500 | 1.3 | 4.0 | 20.1 | 31.9 | 0 | 0.51 | 0.20 | 11% | 41% | 24.7, job 178 |
| all | reads | 32 | 500 | 500 | 1.3 | 2.1 | 6.7 | 11.5 | 0 | 0.00 | 0.15 | 8% | 19% |  |
| all | reads, 10% writes | 32 | 500 | 500 | 1.3 | 2.1 | 6.4 | 18.4 | 0 | 0.08 | 0.15 | 8% | 19% |  |
| all | the same, a job waits for a service | 32 | 500 | 500 | 1.4 | 2.4 | 7.0 | 20.5 | 0 | 0.05 | 0.16 | 9% | 22% |  |
| all | the same, a job reads the table | 32 | 500 | 500 | 1.3 | 3.6 | 17.3 | 30.0 | 0 | 0.42 | 0.21 | 12% | 40% | 21.7, job 172 |
| all | retries of writes | 32 | 500 | 500 | 1.2 | 1.9 | 6.4 | 10.5 | 0 | 0.06 | 0.11 | 11% | 15% |  |
| all | polls of a finished job | 32 | 500 | 500 | 1.1 | 1.8 | 2.4 | 4.7 | 0 | 0.00 | 0.00 | 0% | 9% |  |
| all | one record | 32 | full | 7087 | 3.4 | 13.2 | 17.3 | 35.2 | 0 | 0.00 | 0.12 | 82% | 148% |  |
| all | reads | 32 | full | 5218 | 4.7 | 16.2 | 21.9 | 57.8 | 0 | 0.00 | 0.16 | 83% | 167% |  |
| all | reads, 10% writes | 32 | full | 4526 | 5.9 | 16.8 | 23.7 | 63.1 | 0 | 5.72 | 0.17 | 84% | 146% |  |
| all | writes | 32 | full | 1886 | 14.8 | 34.9 | 46.8 | 103.1 | 0 | 9.47 | 0.24 | 88% | 86% |  |
| writes | reads | 1 | 100 | 100 | 1.9 | 2.8 | 3.1 | 41.1 | 0 | 0.00 | 0.00 | 0% | 4% |  |
| writes | reads, 10% writes | 1 | 100 | 100 | 1.8 | 2.9 | 3.8 | 22.2 | 0 | 0.00 | 0.67 | 1% | 4% |  |
| writes | the same, a job waits for a service | 1 | 100 | 100 | 1.7 | 2.7 | 3.1 | 4.2 | 0 | 0.00 | 0.17 | 1% | 4% |  |
| writes | the same, a job reads the table | 1 | 100 | 100 | 1.8 | 2.8 | 3.1 | 4.8 | 0 | 0.00 | 0.17 | 1% | 20% | 3.0, job 140 |
| writes | reads | 8 | 500 | 500 | 1.0 | 1.5 | 1.8 | 5.4 | 0 | 0.00 | 0.00 | 0% | 8% |  |
| writes | reads, 10% writes | 8 | 500 | 500 | 1.0 | 1.6 | 2.2 | 9.7 | 0 | 0.00 | 0.29 | 3% | 10% |  |
| writes | the same, a job waits for a service | 8 | 500 | 500 | 1.0 | 1.5 | 1.8 | 3.5 | 0 | 0.00 | 0.10 | 1% | 10% |  |
| writes | the same, a job reads the table | 8 | 500 | 500 | 1.1 | 1.6 | 2.1 | 14.2 | 0 | 0.00 | 0.11 | 1% | 26% | 2.3, job 128 |
| writes | reads | 32 | 500 | 500 | 1.0 | 1.5 | 1.8 | 3.8 | 0 | 0.00 | 0.00 | 0% | 8% |  |
| writes | reads, 10% writes | 32 | 500 | 500 | 1.0 | 1.6 | 1.8 | 5.8 | 0 | 0.00 | 0.09 | 1% | 10% |  |
| writes | the same, a job waits for a service | 32 | 500 | 500 | 1.0 | 1.6 | 1.8 | 3.7 | 0 | 0.00 | 0.11 | 1% | 10% |  |
| writes | the same, a job reads the table | 32 | 500 | 500 | 1.1 | 1.6 | 2.2 | 6.9 | 0 | 0.00 | 0.12 | 1% | 27% | 1.8, job 144 |
| writes | retries of writes | 32 | 500 | 500 | 1.2 | 1.9 | 3.3 | 9.1 | 0 | 0.03 | 0.09 | 9% | 15% |  |
| writes | polls of a finished job | 32 | 500 | 500 | 1.0 | 1.5 | 1.9 | 5.1 | 0 | 0.00 | 0.00 | 0% | 7% |  |
| writes | one record | 32 | full | 19551 | 1.5 | 3.6 | 5.1 | 12.4 | 0 | 0.00 | 0.00 | 0% | 272% |  |
| writes | reads | 32 | full | 13350 | 2.1 | 5.5 | 8.0 | 18.8 | 0 | 0.00 | 0.00 | 0% | 277% |  |
| writes | reads, 10% writes | 32 | full | 10683 | 0.4 | 23.0 | 44.3 | 157.0 | 0 | 14.11 | 0.42 | 89% | 208% |  |
| writes | writes | 32 | full | 1572 | 17.7 | 42.8 | 58.3 | 100.7 | 0 | 11.62 | 0.28 | 89% | 86% |  |

### The same as a galdr app

`just bench` in galdr runs this workload on Roc ops. Its `Query.all` stops at 10,000 records, so
the job reads that many and not 100,000.

| Traces | Full rate, 32 connections | Zig ops, per second | Roc ops |
| --- | --- | --- | --- |
| all | one record | 7,087 | 5,984 |
| all | reads | 5,218 | 4,921 |
| all | reads, 10% writes | 4,526 | 3,997 |
| all | writes | 1,886 | 1,449 |
| writes | one record | 19,551 | 16,495 |
| writes | reads | 13,350 | 11,818 |
| writes | reads, 10% writes | 10,683 | 8,060 |

At 500 requests per second, 10% writes, over 32 connections, Roc ops answer with p50 1.5 ms and
p99 7.4 ms (Zig: 1.3 and 6.4).

Many outside calls at once: see `docs/DECISIONS.md`, 2026-12-22, operating a server.

## 2026-12-23: where a call's time goes

Profiles (callgrind, ReleaseSafe) of a server with small records, 1.2 MB JSON documents and 6 MB
uploads. Over half the work of a small call was compiling the same SQL again, so each connection
now keeps its statements (`src/host/sqlite.zig`). Highest rates with 32 connections, httpz,
20,000 records, two runs of 1.5 s each, by turns, on the machine above:

| Traces | Requests | before | after | |
| --- | --- | --- | --- | --- |
| all | one record | 11,614 | 12,972 | +12% |
| all | reads | 8,777 | 9,341 | +6% |
| all | reads, 10% writes | 6,903 | 7,961 | +15% |
| all | writes | 2,751 | 3,418 | +24% |
| writes | reads, 10% writes | 18,095 | 19,432 | +7% |
| writes | writes | 3,008 | 3,477 | +16% |

Reads that keep no trace did not get faster (about 28,000 a second before and after, four runs
each): the server's own work fell from 25 to 19 µs per request, but the kernel's, for the sockets,
is about 80.

A big body costs one pass over it for each time it is parsed or written, 5 to 10 ms per MB. Two
passes are gone: a PUT of 1.2 MB took 84 ms and takes 69, an upload of 6 MB 113 and 95. What is
left for a document sent as a route's whole body: parsed twice (`rest.assemble`, the op's input),
written twice (the input, the record) and hashed once; one that is read is parsed and written
twice, since a REST answer is taken out of the envelope (`rest.respond`).

**Measure a release build.** The same server built without `-Doptimize=ReleaseSafe` is 3 to 12
times slower.

## 2026-12-23: writes share the wait for the disk

`just bench-compare BASE NEW` runs two builds by turns on the same data, so a change of the
machine's speed meets both. Here: v0.11.0 against this version, which shares flushes
(`group_commit`); 32 connections at full rate, 100,000 records, httpz, median of three runs of
2 s. Requests per second, and p99 in ms:

| Traces | Requests | 0.11.0 | Shared |
| --- | --- | --- | --- |
| all | writes | 2,072 (46.5) | 3,819 (24.7) |
| all | reads, 10% writes | 5,432 (21.7) | 6,147 (25.8) |
| writes | writes | 1,638 (64.1) | 3,673 (25.4) |
| writes | reads, 10% writes | 12,296 (34.9) | 16,744 (12.9) |
| writes | writes, each flush 2 ms longer (`--sync-ms 2`) | 336 (289.7) | 2,914 (29.8) |
| writes | writes, one connection | 1,149 (2.9) | 1,063 (3.7) |

- A flush takes 0.1 ms on this virtual disk; 2 ms more is like a network disk.
- One connection has nobody to share with and gains nothing.
- A page cache of 16 MB instead of 2 made no difference that could be measured, and was left out.
