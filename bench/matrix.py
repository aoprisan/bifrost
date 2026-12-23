#!/usr/bin/env python3
"""The target workload of docs/bench.md, and how far the server is from its limit.

usage: matrix.py SERVER_BINARY TRANSPORT [RUNS [SECONDS]]     default: 3 runs, 3 s each

Requests are due at a fixed rate and latency counts from when each was due (load.py). Client
processes send them. Each server starts from a copy of one database of 100,000 items. The
time calls wait for and hold the store lock comes from the server's metrics, its CPU time
from /proc. Prints Markdown. Port 8099.
"""
import asyncio, json, multiprocessing, os, random, re, shutil, signal, statistics, subprocess, sys, tempfile, time

PORT, ITEMS = 8099, 100_000
server, transport = os.path.abspath(sys.argv[1]), sys.argv[2]
RUNS = int(sys.argv[3]) if len(sys.argv) > 3 else 3
SECONDS = float(sys.argv[4]) if len(sys.argv) > 4 else 3
WARM_UP = 0.5
TOKEN = os.environ.get("BENCH_METRICS_TOKEN")  # for galdr, whose /metrics wants one
fork = multiprocessing.get_context("fork")


class Conn:
    async def send(self, method, path, body=None, key=None):
        if not hasattr(self, "w"):
            self.r, self.w = await asyncio.open_connection("127.0.0.1", PORT)
        data = json.dumps(body).encode() if body is not None else b""
        extra = f"Idempotency-Key: {key}\r\n" if key else ""
        if path == "/metrics" and TOKEN:
            extra += f"Authorization: Bearer {TOKEN}\r\n"
        self.w.write(f"{method} {path} HTTP/1.1\r\nHost: x\r\nContent-Length: {len(data)}\r\n{extra}\r\n".encode() + data)
        head = (await self.r.readuntil(b"\r\n\r\n")).decode().lower()
        n = int(re.search(r"content-length: *(\d+)", head)[1])
        return int(head.split()[1]), await self.r.readexactly(n)


def ask(method, path, body=None, key=None):
    async def go():
        c = Conn()
        try:
            return await c.send(method, path, body, key)
        finally:
            if hasattr(c, "w"):
                c.w.close()
    return asyncio.run(go())


def request(mix, rnd, job):
    """What to send next: (method, path, body, key)."""
    item, x = {"id": f"i{rnd.randrange(ITEMS)}"}, rnd.random()
    if mix == "polls":
        return "GET", job, None, None
    if mix == "retries":  # a key that was used before the run
        n = rnd.randrange(1000)
        return "POST", "/op/item.add", {"owner": f"r{n}"}, f"retry{n}"
    if mix == "writes" or mix == "mixed" and x < 0.1:
        return "POST", "/op/item.add", {"owner": "new"}, f"{rnd.getrandbits(96):x}"
    if mix != "gets" and rnd.random() < 0.2:
        return "POST", "/op/item.page", {"owner": f"o{rnd.randrange(ITEMS // 20)}"}, None
    return "POST", "/op/item.get", item, None


def client(pipe, seed, mix, conns, rate, start, stop, job):
    """`rate` requests a second, or with None as many as `conns` connections can."""
    rnd, out = random.Random(seed), []

    async def one(conn, due):
        try:
            ok = (await conn.send(*request(mix, rnd, job)))[0] == 200
        except Exception:
            ok = False
            conn.__dict__.clear()
        out.append((due, (time.time() - due) * 1000, ok))

    async def fixed():
        free, tasks, due = asyncio.Queue(), [], start + rnd.random() / rate
        for _ in range(conns):
            free.put_nowait(Conn())

        async def take(due):
            conn = await free.get()
            await one(conn, due)
            free.put_nowait(conn)

        while due < stop:
            await asyncio.sleep(max(0, due - time.time()))
            tasks.append(asyncio.create_task(take(due)))
            due += 1 / rate
        await asyncio.gather(*tasks)

    async def full():
        async def loop(conn):
            while time.time() < stop:
                await one(conn, time.time())
        await asyncio.gather(*(loop(Conn()) for _ in range(conns)))

    asyncio.run(fixed() if rate else full())
    pipe.send(out)


def job_runner(pipe, op, stop):
    """One job after another; sends when each was running."""
    async def go():
        conn, spans, n = Conn(), [], 0
        while time.time() < stop:
            from_, n = time.time(), n + 1
            _, body = await conn.send("POST", f"/op/{op}", {} if op == "item.scan_job" else {"id": f"i{n}"}, f"{op}{time.time_ns()}")
            url = json.loads(body)["job"]
            while json.loads((await conn.send("GET", url))[1])["status"] in ("queued", "running"):
                await asyncio.sleep(0.01)
            spans.append((from_, time.time()))
            await asyncio.sleep(0.5 if op == "item.scan_job" else 0)
        return spans
    pipe.send(asyncio.run(go()))


def counters(pid):
    text = ask("GET", "/metrics")[1].decode()
    get = lambda name: float(re.search(rf"^{name} (\S+)", text, re.M)[1])
    stat = open(f"/proc/{pid}/stat").read().rsplit(")", 1)[1].split()
    cpu = (int(stat[11]) + int(stat[12])) / os.sysconf("SC_CLK_TCK")
    return [time.time(), cpu] + [get(f"bifrost_store_{x}_seconds_{y}") for x in ("wait", "hold") for y in ("sum", "count")]


def pct(xs, p):
    return xs[min(len(xs) - 1, int(len(xs) * p))] if xs else float("nan")


def run(pid, seed, mix, conns, rate, job_op=None, job=None):
    procs = min(conns, 3 if rate is None else 2)
    start = time.time() + 0.1
    warm, stop = start + WARM_UP, start + WARM_UP + SECONDS
    pipes, ps = [], []

    def spawn(f, *args):
        a, b = fork.Pipe(False)
        p = fork.Process(target=f, args=(b, *args))
        p.start(), pipes.append(a), ps.append(p)

    for i in range(procs):
        share = conns // procs + (i < conns % procs)
        spawn(client, seed * 10 + i, mix, share, rate and rate / procs, start, stop, job)
    if job_op:
        spawn(job_runner, job_op, stop)
    time.sleep(max(0, warm - time.time()))
    a = counters(pid)
    time.sleep(max(0, stop - time.time()))
    b = counters(pid)
    got = [p.recv() for p in pipes]
    for p in ps:
        p.join()
    spans = got.pop() if job_op else []
    seen = [x for part in got for x in part if x[0] >= warm]
    late = sorted(x[1] for x in seen)
    during = sorted(x[1] for x in seen if any(s <= x[0] <= e for s, e in spans))
    took, cpu, wait, waits, hold, holds = (y - x for x, y in zip(a, b))
    return {
        "rate": len(seen) / SECONDS, "p50": pct(late, .5), "p95": pct(late, .95), "p99": pct(late, .99), "max": late[-1],
        "errors": sum(not x[2] for x in seen), "busy": hold / took * 100, "cpu": cpu / took * 100,
        "wait": wait / max(waits, 1) * 1000, "hold": hold / max(holds, 1) * 1000,
        "during": pct(during, .99), "job": statistics.median(e - s for s, e in spans) * 1000 if spans else float("nan"),
    }


def row(trace, name, conns, rate, results, scans=False):
    m = lambda k: statistics.median(r[k] for r in results)
    tail = f"{m('during'):.1f}, job {m('job'):.0f}" if scans else ""
    print(f"| {trace} | {name} | {conns} | {rate or 'full'} | {m('rate'):.0f} | {m('p50'):.1f} | {m('p95'):.1f} | {m('p99'):.1f} | {max(r['max'] for r in results):.1f} "
          f"| {sum(r['errors'] for r in results)} | {m('wait'):.2f} | {m('hold'):.2f} | {m('busy'):.0f}% | {m('cpu'):.0f}% | {tail} |", flush=True)


class Server:
    def __init__(self, cwd, quiet):
        env = os.environ | {"BENCH_METRICS": "1"} | ({"BENCH_TRACE_WRITES": "1"} if quiet else {})
        self.p = subprocess.Popen([server, "serve", "--transport", transport], cwd=cwd, env=env, stderr=subprocess.DEVNULL)
        for _ in range(200):
            try:
                ask("GET", "/_agent/health")
                return
            except OSError:
                time.sleep(0.02)

    def stop(self):
        self.p.send_signal(signal.SIGTERM)
        self.p.wait(30)


def main():
    print("| Traces | Workload | Connections | Due/s | Done/s | p50 ms | p95 | p99 | max | Errors | Lock wait ms | Lock hold ms | Lock busy | Server CPU | p99 during a job, its ms |")
    print("|" + " --- |" * 15)
    with tempfile.TemporaryDirectory() as seeded:
        s = Server(seeded, False)
        for i in range(0, ITEMS, 5000):
            assert ask("POST", "/op/item.fill", {"from": i, "count": 5000}, f"fill{i}")[0] == 200
        for n in range(1000):
            assert ask("POST", "/op/item.add", {"owner": f"r{n}"}, f"retry{n}")[0] == 200
        time.sleep(1)  # the worker builds the index
        s.stop()
        for quiet in (False, True):
            trace = "writes" if quiet else "all"
            with tempfile.TemporaryDirectory() as d:
                shutil.copytree(seeded, d, dirs_exist_ok=True)
                s = Server(d, quiet)

                def cell(name, mix, conns, rate, **kw):
                    row(trace, name, conns, rate, [run(s.p.pid, seed, mix, conns, rate, **kw) for seed in range(RUNS)], kw.get("job_op") == "item.scan_job")

                try:
                    for conns, rate in ((1, 100), (8, 500), (32, 500)):
                        cell("reads", "reads", conns, rate)
                        cell("reads, 10% writes", "mixed", conns, rate)
                        cell("the same, a job waits for a service", "mixed", conns, rate, job_op="item.ship_job")
                        cell("the same, a job reads the table", "mixed", conns, rate, job_op="item.scan_job")
                    job = json.loads(ask("POST", "/op/item.scan_job", {}, "poll")[1])["job"]
                    time.sleep(2)
                    for name, mix in (("retries of writes", "retries"), ("polls of a finished job", "polls")):
                        cell(name, mix, 32, 500, job=job)
                    for name, mix in (("one record", "gets"), ("reads", "reads"), ("reads, 10% writes", "mixed"), ("writes", "writes")):
                        cell(name, mix, 32, None)
                finally:
                    s.stop()


if __name__ == "__main__":
    main()
