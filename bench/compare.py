#!/usr/bin/env python3
"""Two or more builds of the benchmark server against each other, at full rate.

usage: compare.py [--sync-ms MS] [--conns N] [--rounds N] [--seconds S] [--transport T] BINARY...

Every round runs each build once, in turn, so whatever else the machine does falls on all of
them. Each run starts from a copy of one database of 100,000 items. Prints the median of the
rounds as Markdown. `--sync-ms` makes every disk sync take that much longer (slow_sync.c,
needs `cc`). Port 8099; the client is matrix.py's.
"""
import argparse, os, shutil, statistics, subprocess, sys, tempfile, time

p = argparse.ArgumentParser()
p.add_argument("--sync-ms", type=float, default=0)
p.add_argument("--conns", type=int, default=32)
p.add_argument("--rounds", type=int, default=5)
p.add_argument("--seconds", type=float, default=2)
p.add_argument("--transport", default="httpz")
p.add_argument("--mixes", default="gets,reads,mixed,writes")
p.add_argument("--traces", default="all,writes")
p.add_argument("binary", nargs="+")
args = p.parse_args()

sys.argv = ["matrix.py", args.binary[0], args.transport, str(args.rounds), str(args.seconds)]
sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import matrix

names = {"gets": "one record", "reads": "reads", "mixed": "reads, 10% writes", "writes": "writes"}


def main():
    with tempfile.TemporaryDirectory() as seeded, tempfile.TemporaryDirectory() as lib:
        s = matrix.Server(seeded, False)
        for i in range(0, matrix.ITEMS, 5000):
            assert matrix.ask("POST", "/op/item.fill", {"from": i, "count": 5000}, f"fill{i}")[0] == 200
        time.sleep(1)  # the worker builds the index
        s.stop()
        if args.sync_ms:
            here = os.path.dirname(os.path.abspath(__file__))
            subprocess.run(["cc", "-shared", "-fPIC", "-o", f"{lib}/slow_sync.so", f"{here}/slow_sync.c", "-ldl"], check=True)
            os.environ |= {"LD_PRELOAD": f"{lib}/slow_sync.so", "BENCH_SYNC_MS": str(args.sync_ms)}
        print("| Traces | Workload | Build | Done/s | p50 ms | p99 | Errors | Lock hold ms | Server CPU |")
        print("|" + " --- |" * 9)
        for trace in args.traces.split(","):
            for mix in args.mixes.split(","):
                results = {b: [] for b in args.binary}
                for n in range(args.rounds):
                    for b in args.binary:
                        with tempfile.TemporaryDirectory() as d:
                            shutil.copytree(seeded, d, dirs_exist_ok=True)
                            matrix.server = os.path.abspath(b)
                            s = matrix.Server(d, trace == "writes")
                            try:
                                results[b].append(matrix.run(s.p.pid, n, mix, args.conns, None))
                            finally:
                                s.stop()
                for b, r in results.items():
                    m = lambda k: statistics.median(x[k] for x in r)
                    print(f"| {trace} | {names[mix]} | {os.path.basename(b)} | {m('rate'):.0f} | {m('p50'):.1f} | {m('p99'):.1f} "
                          f"| {sum(x['errors'] for x in r)} | {m('hold'):.3f} | {m('cpu'):.0f}% |", flush=True)


if __name__ == "__main__":
    main()
