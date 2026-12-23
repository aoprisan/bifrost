#!/usr/bin/env python3
"""Kills tests/crash/main.zig (SIGKILL) around its outside calls, once per way a call can
run, and checks what a caller finds after the restart: one charge, one receipt, one paid
order, and an answer that says so. Standard library only.

usage: crash.py SERVER_BINARY TRANSPORT PORT [SEED]
"""
import http.client, http.server, json, os, random, subprocess, sys, tempfile, threading, time, urllib.error, urllib.request

BIN, TRANSPORT, PORT = os.path.abspath(sys.argv[1]), sys.argv[2], int(sys.argv[3])
SEED = int(sys.argv[4]) if len(sys.argv) > 4 else random.randrange(1 << 32)
rng = random.Random(SEED)
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
SERVICES = ("pay.charge", "mail.receipt")
# Before the service acts, after it acted but before it answers, for each service; then a
# moment after the last answer, while the server writes and replies.
POINTS = [(s, when) for s in SERVICES for when in ("before", "after")] + [("mail.receipt", "answered")] * 10


class World:
    """The services: they act once per Idempotency-Key, as a payment provider does."""
    def reset(self, point):
        self.asked, self.acted, self.point, self.reached = [], {}, point, threading.Event()

    def hit(self, service, when):
        if self.point != (service, when):
            return False
        self.point = None
        self.reached.set()
        return True


world = World()


class Services(http.server.BaseHTTPRequestHandler):
    def do_POST(self):
        w, service, key = world, self.path[1:], self.headers["Idempotency-Key"]
        body = self.rfile.read(int(self.headers["Content-Length"])).decode()
        w.asked.append((service, key, body))
        self.close_connection = True
        if w.hit(service, "before"):
            return
        ident = w.acted.setdefault((service, key), f"{service}_{len(w.acted)}")
        if w.hit(service, "after"):
            return
        data = json.dumps({"id": ident}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)
        self.wfile.flush()
        w.hit(service, "answered")

    def handle_one_request(self):
        try:
            super().handle_one_request()
            if world.point is None and world.reached.is_set() and not getattr(world, "killed", True):
                time.sleep(0.5)  # keep the connection open until the server is dead
        except OSError:
            pass

    def log_message(self, *_):
        pass


services = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Services)
services.daemon_threads = True
threading.Thread(target=services.serve_forever, daemon=True).start()

failures = []


class Server:
    def __init__(self, cwd):
        self.cwd = cwd
        self.env = os.environ | {"CRASH_SERVICES": f"http://127.0.0.1:{services.server_port}", "CRASH_PORT": str(PORT)}
        self.env.pop("AGENT_CONTRACT_AUTO_APPROVE", None)

    def start(self):
        self.p = subprocess.Popen([BIN, "serve", "--transport", TRANSPORT], cwd=self.cwd, env=self.env, stderr=open(f"{self.cwd}/log", "a"))
        for _ in range(500):
            try:
                return self.request("/_agent/health")
            except OSError:
                time.sleep(0.01)
        sys.exit("crash: the server does not start\n" + open(f"{self.cwd}/log").read())

    def kill(self):
        self.p.kill()
        self.p.wait()

    def request(self, path, body=None, key=None):
        req = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", None if body is None else json.dumps(body).encode())
        if key:
            req.add_header("Idempotency-Key", key)
        try:
            res = opener.open(req, timeout=20)
        except urllib.error.HTTPError as e:
            res = e
        return res.status, json.loads(res.read())

    def cli(self, *args):
        return subprocess.Popen([BIN, *args], cwd=self.cwd, env=self.env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)

    def until(self, url, done, seconds=5):
        end = time.time() + seconds
        while True:
            doc = self.request(url)[1]
            if doc["status"] in done or time.time() > end:
                return doc
            time.sleep(0.01)


def quietly(f, *args):
    try:
        f(*args)
    except (OSError, ValueError, http.client.HTTPException):
        pass


# Each way: `go` starts the call (in a thread, which the kill cuts off), `after` does what
# a caller or a human does once the server is back, and returns the answer in the end.

def live(s, body, key):
    path = "/op/order.pay"
    return (lambda: s.request(path, body, key)), (lambda: s.request(path, body, key)[1])


def commit(s, body, key):
    token = s.request("/op/order.pay?mode=plan", body, key)[1]["plan"]["commit_token"]
    send = lambda: s.request("/op/order.pay/commit", {"commit_token": token}, key)
    return send, (lambda: send()[1])


def job(s, body, key):
    s.request("/op/order.pay_job", body, key)
    return None, (lambda: s.request("/op/order.pay_job", body, key)[1] and finished(s, "order.pay_job", body, key))


def commit_job(s, body, key):
    token = s.request("/op/order.pay_job?mode=plan", body, key)[1]["plan"]["commit_token"]
    s.request("/op/order.pay_job/commit", {"commit_token": token}, key)
    return None, (lambda: finished(s, "order.pay_job", body, key))


def finished(s, op, body, key):
    """The job's answer: by its URL, or at once when the job has ended."""
    first = s.request(f"/op/{op}", body, key)[1]
    return first if first["ok"] else s.until(first["job"], ("succeeded", "failed")).get("response")


def approve(s, url):
    """As a human does: look, approve what waits, and do so again when told to."""
    for _ in range(3):
        if s.request(url)[1]["status"] != "pending":
            return
        s.cli("approvals", "approve", url.rsplit("/", 1)[1]).wait(20)


def approval(op):
    def way(s, body, key):
        url = s.request(f"/op/{op}", body, key)[1]["approval"]
        cli = []

        def after():
            cli[0].wait(20)
            # An approval whose call is done must not wait for a human.
            paid = s.request("/op/order.get", {"id": body["id"]})[1]["data"]["times_paid"]
            waits = s.request(url)[1]["status"] == "pending"
            approve(s, url)
            if paid and waits:
                return {"ok": False, "error": "done, yet its approval was pending"}
            if op.endswith("_job"):
                return finished(s, op, body, key)
            return s.request(f"/op/{op}", body, key)[1]
        return (lambda: cli.append(s.cli("approvals", "approve", url.rsplit("/", 1)[1]))), after
    return way


WAYS = {
    "call": live, "commit": commit, "job": job, "job from a commit": commit_job,
    "approval": approval("order.pay_gated"), "job from an approval": approval("order.pay_gated_job"),
}


def run(s, name, point, n):
    world.reset(None)
    oid = s.request("/op/order.add", {"cents": 100 + n}, f"add{n}")[1]["data"]["id"]
    body, key = {"id": oid}, f"pay{n}"
    world.reset(point)
    world.killed = False
    go, after = WAYS[name](s, body, key)
    t = threading.Thread(target=quietly, args=(go,)) if go else None
    if t:
        t.start()
    if not world.reached.wait(10):
        sys.exit(f"crash: {name}: the server never asked {point}")
    delay = rng.uniform(0, 0.004) if point[1] == "answered" else 0
    time.sleep(delay)
    s.kill()
    world.killed = True
    if t:
        t.join()
    s.start()
    if point[1] != "answered" and name in ("call", "commit"):
        # Its caller has not come back yet, and the service may have acted: hands off.
        status, other = s.request("/op/order.pay", body, f"other{n}")
        if status != 503 or other["error"]["code"] != "records_in_doubt":
            failures.append(f"{name}, killed {point[1]} {point[0]}: another call went on: {status} {json.dumps(other)[:200]}")
    answer = after()
    order = s.request("/op/order.get", {"id": oid})[1]["data"]

    wrong = []
    if not (answer and answer.get("ok")):
        wrong.append(f"answer {json.dumps(answer)[:300]}")
    if order["times_paid"] != 1:
        wrong.append(f"order {order}")
    for service in SERVICES:
        acts = sum(1 for (a, _) in world.acted if a == service)
        if acts != 1:
            wrong.append(f"{service} acted {acts} times")
    # The same call asks each service with one key and one body.
    if len(set(world.asked)) != len(SERVICES):
        wrong.append(f"asked {world.asked}")
    if wrong:
        failures.append(f"{name}, killed {point[1]} {point[0]} (+{delay * 1000:.1f} ms): " + "; ".join(wrong))


with tempfile.TemporaryDirectory() as tmp:
    s = Server(tmp)
    s.start()
    n = 0
    for name in WAYS:
        for point in POINTS:
            n += 1
            run(s, name, point, n)
    s.p.terminate()
    if s.p.wait(10) != 0:
        failures.append("the server did not stop cleanly")
    log = open(f"{tmp}/log").read()
    if "panic" in log:
        failures.append(log)

if failures:
    sys.exit(f"crash ({TRANSPORT}, seed {SEED}): {len(failures)} of {n} went wrong\n" + "\n".join(failures))
print(f"crash ({TRANSPORT}, seed {SEED}): {n} kills, each order paid once")
