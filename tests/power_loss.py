#!/usr/bin/env python3
"""Pull the plug on a server under writes: every answered write must be on the disk.

usage: power_loss.py BENCH_BINARY [ROUNDS]

power/synced.c, preloaded, keeps what each database file held at its last sync. Clients write
as fast as they can; the server is killed; and a new server starts on the synced state alone,
as after a power loss. It must have every write that was answered, and a retry of one that was
not answered must work. A last run with `durable_writes = false` must lose writes: a test that
cannot fail proves nothing. Linux, needs `cc`. Port 8099.
"""
import http.client, json, os, random, shutil, signal, subprocess, sys, tempfile, threading, time

PORT = 8099
bench = os.path.abspath(sys.argv[1])
rounds = int(sys.argv[2]) if len(sys.argv) > 2 else 6
here = os.path.dirname(os.path.abspath(__file__))


def start(cwd, transport, **env):
    p = subprocess.Popen([bench, "serve", "--transport", transport], cwd=cwd, env=os.environ | env, stderr=open(os.path.join(cwd, "log"), "a"))
    for _ in range(200):
        try:
            if post("/op/item.get", {"id": "none"})[0] == 422:
                return p
        except OSError:
            time.sleep(0.02)
    sys.exit(f"the server did not start: {open(os.path.join(cwd, 'log')).read()}")


def post(path, body, key=None, conn=None):
    c = conn or http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
    c.request("POST", path, json.dumps(body), {"Idempotency-Key": key} if key else {})
    r = c.getresponse()
    return r.status, json.loads(r.read())


def round_(lib, transport, seed, **env):
    """(answered writes, of which lost)"""
    rnd = random.Random(seed)
    with tempfile.TemporaryDirectory() as live, tempfile.TemporaryDirectory() as disk:
        p = start(live, transport, LD_PRELOAD=lib, SYNCED_DIR=disk, **env)
        answered, unanswered, stop = {}, set(), threading.Event()

        def client(n):
            c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
            for i in range(10**9):
                key = f"w{n}-{i}"
                try:
                    status, body = post("/op/item.add", {"owner": key}, key, c)
                    assert status == 200, body
                    answered[key] = body["data"]["id"]
                except (OSError, http.client.HTTPException):
                    unanswered.add(key)
                    return
                if stop.is_set():
                    return

        threads = [threading.Thread(target=client, args=(n,)) for n in range(16)]
        for t in threads:
            t.start()
        time.sleep(0.3 + rnd.random())
        p.send_signal(signal.SIGKILL)
        p.wait()
        stop.set()
        for t in threads:
            t.join()
        # What was on the disk, and nothing of what was in memory.
        with tempfile.TemporaryDirectory() as after:
            for f in ("bench.sqlite", "bench.sqlite-wal"):
                if os.path.exists(os.path.join(disk, f)):
                    shutil.copy(os.path.join(disk, f), after)
            p = start(after, transport, **env)
            c = http.client.HTTPConnection("127.0.0.1", PORT, timeout=10)
            try:
                lost = [k for k, i in answered.items() if post("/op/item.get", {"id": i}, conn=c)[0] != 200]
                for key in unanswered:
                    assert post("/op/item.add", {"owner": key}, key, c)[0] == 200, "a retry failed"
            finally:
                p.send_signal(signal.SIGTERM)
                p.wait(30)
        return len(answered), len(lost)


with tempfile.TemporaryDirectory() as d:
    lib = os.path.join(d, "synced.so")
    subprocess.run(["cc", "-shared", "-fPIC", "-o", lib, os.path.join(here, "power", "synced.c"), "-ldl", "-lpthread"], check=True)
    for n in range(rounds):
        transport = ("httpz", "std_io")[n % 2]
        wrote, lost = round_(lib, transport, n)
        print(f"power-loss: {transport}: {wrote} answered writes, {lost} lost", flush=True)
        if lost or wrote < 100:
            sys.exit("power-loss: failed")
    wrote, lost = round_(lib, "httpz", 99, BENCH_NOT_DURABLE="1")
    print(f"power-loss: without durable writes: {wrote} answered, {lost} lost")
    if not lost:
        sys.exit("power-loss: this test would not notice a lost write")
