#!/usr/bin/env python3
"""Load for bench/main.zig: `load.py SERVER_BINARY TRANSPORT [SECONDS]` (docs/bench.md).

Requests are due at a fixed rate and latency counts from when each was due, so a stall
shows as many late requests, not as one. Prints one Markdown table row per workload.
"""
import asyncio, json, os, platform, random, signal, subprocess, sys, tempfile, time

HOST, PORT = "127.0.0.1", 8099
server, transport = os.path.abspath(sys.argv[1]), sys.argv[2]
seconds = float(sys.argv[3]) if len(sys.argv) > 3 else 5
ITEMS = 1000


class Pool:
    """`size` kept-alive connections; a request waits for a free one."""
    def __init__(self, size):
        self.free = asyncio.Queue()
        for _ in range(size):
            self.free.put_nowait(None)

    async def call(self, op, body, key=None):
        conn = await self.free.get()
        try:
            if conn is None:
                conn = await asyncio.open_connection(HOST, PORT)
            r, w = conn
            data = json.dumps(body).encode()
            head = f"POST /op/{op} HTTP/1.1\r\nHost: x\r\nContent-Type: application/json\r\nContent-Length: {len(data)}\r\n"
            if key:
                head += f"Idempotency-Key: {key}\r\n"
            w.write(head.encode() + b"\r\n" + data)
            lines = (await r.readuntil(b"\r\n\r\n")).decode().split("\r\n")
            n = next(int(l.split(":")[1]) for l in lines if l.lower().startswith("content-length:"))
            answer = await r.readexactly(n)
            return int(lines[0].split()[1]), answer
        except Exception:
            conn = None
            raise
        finally:
            self.free.put_nowait(conn)


def pct(xs, p):
    return xs[min(len(xs) - 1, int(len(xs) * p))] if xs else float("nan")


async def workload(name, conns, rate, write_share, outside, ids):
    """`outside`: None, "call" or "job": one slow op in flight all the time."""
    pool, side = Pool(conns), Pool(1)
    late, errors, slow = [], [0], [0]
    start = time.perf_counter() + 0.05
    stop = start + seconds

    async def one(due):
        try:
            if random.random() < write_share:
                status, _ = await pool.call("item.add", {"owner": "o"}, f"w{random.getrandbits(64):x}")
            else:
                status, _ = await pool.call("item.get", {"id": random.choice(ids)})
            errors[0] += status != 200
        except Exception:
            errors[0] += 1
        late.append((time.perf_counter() - due) * 1000)

    async def outsider():
        while time.perf_counter() < stop:
            op = "item.ship_job" if outside == "job" else "item.ship"
            status, _ = await side.call(op, {"id": random.choice(ids)}, f"s{random.getrandbits(64):x}")
            errors[0] += status not in (200, 202)
            slow[0] += 1
            if outside == "job":
                await asyncio.sleep(1)

    side_task = asyncio.create_task(outsider()) if outside else None
    tasks = []
    due = start
    while due < stop:
        await asyncio.sleep(max(0, due - time.perf_counter()))
        tasks.append(asyncio.create_task(one(due)))
        due += 1 / rate
    await asyncio.gather(*tasks)
    took = time.perf_counter() - start
    if side_task:
        await side_task
    late.sort()
    print(f"| {transport} | {name} | {conns} | {rate} | {len(late) / took:.0f} | {pct(late, .5):.1f} | {pct(late, .95):.1f} | {pct(late, .99):.1f} | {late[-1]:.1f} | {errors[0]} |", flush=True)


async def main():
    pool = Pool(8)
    for _ in range(100):
        try:
            await pool.call("item.get", {"id": "x"})
            break
        except OSError:
            await asyncio.sleep(0.05)
    made = await asyncio.gather(*(pool.call("item.add", {"owner": f"o{i % 50}"}, f"seed{i}") for i in range(ITEMS)))
    ids = [json.loads(b)["data"]["id"] for _, b in made]
    await workload("reads", 32, 400, 0, None, ids)
    await workload("reads, 10% writes", 32, 400, .1, None, ids)
    for conns in (1, 8, 32):
        await workload("reads during outside calls", conns, 200, 0, "call", ids)
    await workload("reads, 10% writes, outside calls", 32, 200, .1, "call", ids)
    await workload("reads during a job", 32, 200, 0, "job", ids)


with tempfile.TemporaryDirectory() as d:
    p = subprocess.Popen([server, "serve", "--transport", transport], cwd=d, stderr=subprocess.DEVNULL)
    try:
        asyncio.run(main())
    finally:
        p.send_signal(signal.SIGTERM)
        p.wait(20)
