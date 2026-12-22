#!/usr/bin/env python3
"""Who can do what (docs/deployment.md, "Who can use what"): two users, Ana and Bo, an
anonymous caller and an operator against one server (tests/access/main.zig), over /op, REST
routes, MCP and the live channel. Standard library only. Port 8097.

usage: access.py SERVER TRANSPORT
"""
import base64, json, os, pathlib, re, socket, sqlite3, subprocess, sys, tempfile, time, urllib.error, urllib.request

PORT = 8097
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
failures = []
keys = iter(range(10**6))


def check(ok, what):
    if not ok:
        failures.append(what)


def same(got, want, what):
    check(got == want, f"{what}: got {str(got)[:300]}, want {str(want)[:300]}")


class Answer:
    def __init__(self, status, headers, text):
        self.status, self.headers, self.text = status, headers, text

    @property
    def json(self):
        try:
            return json.loads(self.text)
        except ValueError:
            return {}


def http(method, path, body=None, who=None, **headers):
    if path == "/notes":
        headers.setdefault("Idempotency_Key", f"r{next(keys)}")
    data = body if body is None or isinstance(body, bytes) else json.dumps(body, separators=(",", ":")).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{PORT}{path}", data, method=method)
    if who:
        req.add_header("Authorization", f"Bearer {who}")
    for k, v in headers.items():
        req.add_header(k.replace("_", "-"), v)
    try:
        res = opener.open(req, timeout=10)
    except urllib.error.HTTPError as e:
        res = e
    return Answer(res.status, res.headers, res.read().decode())


def op(name, body, who=None, key=None, **headers):
    return http("POST", f"/op/{name}", body, who, Idempotency_Key=key or f"k{next(keys)}", **headers)


def mcp(name, args, who=None, **headers):
    msg = {"jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": {"name": name, "arguments": args, "_meta": {"idempotency_key": f"m{next(keys)}"}}}
    return http("POST", "/mcp", msg, who, Accept="application/json, text/event-stream", **headers)


class Live:
    """A WebSocket on /live, as far as this test needs one."""

    def __init__(self, token=None, origin=None):
        self.s = socket.create_connection(("127.0.0.1", PORT), timeout=5)
        self.s.sendall((
            f"GET /live{'?token=' + token if token else ''} HTTP/1.1\r\nHost: x\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
            + (f"Origin: {origin}\r\n" if origin else "")
            + f"Sec-WebSocket-Key: {base64.b64encode(os.urandom(16)).decode()}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
        head = b""
        while b"\r\n\r\n" not in head:
            c = self.s.recv(1)
            if not c:
                break
            head += c
        self.status = int(head.split(b" ")[1])

    def send(self, message):
        data, mask = json.dumps(message).encode(), os.urandom(4)
        assert len(data) < 126
        self.s.sendall(bytes([0x81, 0x80 | len(data)]) + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))

    def read(self, wait=2.0):
        """The next message, ("closed", code), or None when nothing comes."""
        self.s.settimeout(wait)
        try:
            while True:
                head = self.exactly(2)
                n = head[1] & 127
                if n == 126:
                    n = int.from_bytes(self.exactly(2), "big")
                data = self.exactly(n)
                if head[0] & 15 == 1:
                    return json.loads(data)
                if head[0] & 15 == 8:
                    return ("closed", int.from_bytes(data[:2], "big"))
        except TimeoutError:
            return None
        except (ConnectionError, EOFError):
            return ("closed", None)

    def exactly(self, n):
        out = b""
        while len(out) < n:
            c = self.s.recv(n - len(out))
            if not c:
                raise EOFError
            out += c
        return out


def rows():
    con = sqlite3.connect("access.sqlite")
    try:
        return {
            t: [r for r in con.execute(f"SELECT * FROM {t} ORDER BY 1, 2") if r[0] != "_seen"]  # when each user was here
            for t in ("records", "jobs", "approvals", "plans", "idempotency")
        }
    finally:
        con.close()


def mails():
    m = re.search(r'bifrost_outside_calls_total\{service="mail.send",outcome="ok"\} (\d+)', http("GET", "/metrics", who="metrics-token").text)
    return int(m[1]) if m else 0


def trace(answer):
    return f"/_agent/trace/{answer.headers['X-Trace-Id'] or answer.json['trace']}"


def users():
    """Ana by a REST route without a key, Bo with one. Tokens appear in the answers alone."""
    a = http("POST", "/users", {"name": "ana"})
    b = op("user.register", {"name": "bo"}, key="reg-bo")
    ana, bo = a.json["token"], b.json["data"]["token"]
    again = op("user.register", {"name": "bo"}, key="reg-bo")
    same(again.json["data"]["token"], bo, "a retried registration")
    over_mcp = mcp("user_register", {"name": "cy"})
    cy = over_mcp.json["result"]["structuredContent"]["token"]
    for what, answer, token in [("REST", a, ana), ("/op", b, bo), ("a retry", again, bo), ("MCP", over_mcp, cy)]:
        path = f"/_agent/trace/{over_mcp.json['result']['_meta']['trace']}" if what == "MCP" else trace(answer)
        for who in (None, token):
            for end in ("", "/replay"):
                check(token not in http("GET", path + end, who=who).text, f"the trace{end} of a registration over {what} holds the token")
        # Without a credential nothing leads from a trace to the token.
        doc = http("GET", path)
        if doc.status == 200:
            t = doc.json
            for key in (t.get("idempotency_key"), t.get("trace"), path.rsplit("/", 1)[1]):
                if key:
                    got = op("user.register", t.get("input") or {}, key=key)
                    check(token not in got.text, f"the trace of a registration over {what} leads to its token")
    con = sqlite3.connect("access.sqlite")
    same(con.execute("SELECT count(*) FROM credentials WHERE hash IN (?, ?)", (ana, bo)).fetchone(), (0,), "tokens kept as they are")
    con.close()
    return ana, bo


def refused(ana, bo, note):
    """Calls that are refused leave nothing behind, and their answers name no credential."""
    before, sent = rows(), mails()
    bad = "0" * 64
    for who in (None, bad):
        for name, body in [("note.put", {"text": "x"}), ("note.get", {"id": note}), ("note.purge", {"id": note}), ("note.send", {"id": note}), ("note.report", {})]:
            for a in (op(name, body, who), op(f"{name}?mode=plan", body, who), op(f"{name}/commit", {"commit_token": "ct_x"}, who)):
                same((a.status, a.json["error"]["code"]), (401, "unauthorized"), f"{name} by {who or 'nobody'}")
                check(bad not in a.text, f"{name}: the refusal holds the credential")
                check(bad not in http("GET", trace(a)).text, f"{name}: the refusal's trace holds the credential")
            m = mcp(name.replace(".", "_"), body, who).json["result"]
            check(m["isError"] and '"unauthorized"' in json.dumps(m).replace("\\", ""), f"{name} over MCP by {who or 'nobody'}: {m}")
        same(http("POST", "/notes", {"text": "x"}, who).status, 401, "REST write")
        same(http("GET", f"/notes/{note}", who=who).status, 401, "REST read")
    # An input cannot say who calls.
    for a in (op("note.put", {"text": "x", "_caller": "ana"}, bo), op("note.hello", {"_caller": "ana"}), http("POST", "/notes", {"text": "x", "_caller": "ana"}, bo)):
        same(a.status, 400, "an input with _caller")
    # Another user's note is not there; the app says so (note.get, mine()).
    for name in ("note.get", "note.purge", "note.send"):
        same(op(name, {"id": note}, bo).json["error"]["code"], "note_not_found", f"{name} on Ana's note by Bo")
    same(http("GET", f"/notes/{note}", who=bo).status, http("GET", "/notes/note_none", who=bo).status, "REST: Ana's note and none")
    same(mails(), sent, "mail sent by refused calls")
    after = rows()
    # An op's own error is an answer like others, kept for the retries of its key.
    after["idempotency"] = before["idempotency"]
    same(after, before, "what refused calls wrote")


def documents(ana, bo, note):
    """What Ana's calls left is hers: traces, a job, approvals, a plan, stored answers."""
    put = op("note.put", {"text": "second"}, ana, key="same")
    theirs = op("note.put", {"text": "second"}, bo, key="same")
    check(put.json["data"]["id"] != theirs.json["data"]["id"], "one key, two callers, one note")
    for who in (None, bo):
        # Ana's key as the store writes it is not a way to her answer.
        got = op("note.put", {"text": "second"}, who, key="ana/same")
        check(put.json["data"]["id"] not in got.text, "a key names another caller's answer")
    failed = op("note.get", {"id": "none"}, ana)
    rest = http("GET", f"/notes/{note}", who=ana)
    over_mcp = mcp("note_get", {"id": note}, ana)
    wrong = op("note.get", {"nope": 1}, ana)
    plan = op("note.put?mode=plan", {"text": "planned"}, ana, key="plan")
    job = op("note.report", {}, ana).json["job"]
    wait = op("note.purge", {"id": put.json["data"]["id"]}, ana).json["approval"]
    urls = [trace(a) for a in (put, failed, rest, wrong, plan)] + [trace(put) + "/replay", job, wait]
    urls.append(f"/_agent/trace/{over_mcp.json['result']['_meta']['trace']}")
    for url in urls:
        same([http("GET", url, who=w).status for w in (ana, bo, None, "0" * 64)], [200, 404, 404, 404], url)
        # As if it did not exist.
        none = re.sub(r"_[0-9a-f]{8}", "_00000000", url)
        plain = lambda a: {k: v for k, v in a.json.items() if k != "trace"}
        same(plain(http("GET", url, who=bo)), plain(http("GET", none, who=bo)), f"{url} for Bo")
    same(http("GET", job, who=bo, Accept="text/event-stream").status, 404, "Ana's job as events, for Bo")

    token = {"commit_token": plan.json["plan"]["commit_token"]}
    for who, key in [(bo, "plan"), (bo, "ana/plan")]:
        a = op("note.put/commit", token, who, key=key)
        check(a.status >= 400 and "planned" not in a.text, f"Bo commits Ana's plan: {a.status} {a.text}")
        same(a.json["error"]["code"], "plan_expired", "Ana's plan for Bo")
    same(op("note.put/commit", token, ana, key="plan").status, 200, "Ana commits her plan")
    # A plan of a read has no key, and its answer is the data.
    read = http("POST", "/op/note.get?mode=plan", {"id": note}, ana).json["plan"]["commit_token"]
    a = http("POST", "/op/note.get/commit", {"commit_token": read}, bo)
    check("first" not in a.text, "Bo reads Ana's note by committing her plan")
    jobs = http("POST", "/op/note.report?mode=plan", {}, ana).json["plan"]["commit_token"]
    same(http("POST", "/op/note.report/commit", {"commit_token": jobs}, ana).status, 202, "Ana commits a job")
    a = http("POST", "/op/note.report/commit", {"commit_token": jobs}, bo)
    same(a.status, 410, "Ana's committed job for Bo")
    return wait


def operators(binary, ana, wait):
    """Operators' ops and approvals need the binary and the database."""
    a = op("note.wipe", {})
    same(a.status, 404, "an operators' op over HTTP")
    check("note.wipe" not in json.dumps(a.json["error"].get("next", [])), "an operators' op is suggested")
    check("Unknown tool" in mcp("note_wipe", {}).text, "an operators' op over MCP")
    same(op("note.watch", {}).status, 404, "a live command over HTTP")
    check("Unknown tool" in mcp("note_watch", {}).text, "a live command over MCP")
    tools = http("POST", "/mcp", {"jsonrpc": "2.0", "id": 1, "method": "tools/list"}).text
    for name, text in [("tools/list", tools)] + [(p, http("GET", p).text) for p in ("/_agent/ops", "/openapi.json", "/llms.txt", "/.well-known/agent-card.json")]:
        check(len(text) > 100 and not re.search("note[._]wipe", text), f"{name} lists an operators' op")
    for method in ("POST", "PUT", "DELETE"):
        check(http(method, wait, {"status": "approved"}, ana).status in (404, 405), f"{method} on an approval")
    same(http("GET", wait, who=ana).json["status"], "pending", "the approval")
    note = http("GET", wait, who=ana)
    done = subprocess.run([binary, "approvals", "approve", wait.rsplit("/", 1)[1]], capture_output=True, text=True, timeout=20)
    same((done.returncode, http("GET", wait, who=ana).json["status"]), (0, "approved"), f"an operator's approval {done.stderr} {note.text}")
    for who in (None, ana, "0" * 64):
        same(http("GET", "/metrics", who=who).status, 401, "metrics without their token")
    same(op("note.put", {"text": "x"}, "metrics-token").status, 401, "the metrics token as a credential")
    same(http("GET", "/_agent/health").status, 200, "health")


def site():
    for path, accept, body in [("/ui", "text/html", "<p>home</p>"), ("/ui/any/page", "text/html", "<p>home</p>"), ("/ui/app.js", "*/*", "1")]:
        same(http("GET", path, Accept=accept).text, body, path)
    for path in ("/ui/../access.sqlite", "/ui/%2e%2e/access.sqlite", "/ui/.env", "/ui//etc/passwd", "/access.sqlite", "/uix"):
        same(http("GET", path).status, 404, path)


def origins(ana, transport):
    ours, other = "https://app.example", "https://evil.example"
    ask = dict(Access_Control_Request_Method="POST", Access_Control_Request_Headers="authorization")
    allowed = lambda a: a.headers["Access-Control-Allow-Origin"]
    for path in ("/op/note.put", "/notes", "/mcp"):
        same(allowed(http("OPTIONS", path, Origin=ours, **ask)), ours, f"preflight of {path}")
        same(allowed(http("OPTIONS", path, Origin=other, **ask)), None, f"preflight of {path} from elsewhere")
    for path in ("/_agent/ops", "/_agent/trace/none", "/notes/none", "/nothing"):
        same((allowed(http("GET", path, Origin=ours)), allowed(http("GET", path, Origin=other))), (ours, None), f"{path} read by a page")
    # /mcp refuses unknown origins before it looks at the call (DNS rebinding).
    before = rows()
    for origin in (other, "null", "http://localhost.evil.example", "http://localhost@evil.example"):
        same(mcp("note_put", {"text": "x"}, ana, Origin=origin).status, 403, f"MCP from {origin}")
    same(rows(), before, "what refused origins wrote")
    for origin in ("https://agent.example", "http://localhost:3000"):
        same(mcp("note_get", {"id": "none"}, ana, Origin=origin).status, 200, f"MCP from {origin}")


def limits(ana):
    before = rows()
    text = lambda n: {"text": "x" * n}
    for a, what in [
        (op("note.put", text(5000), ana), "/op over max_body"),
        (mcp("note_put", text(5000), ana), "MCP over max_body"),
        (http("POST", "/users", {"name": "x" * 5000}), "REST over max_body"),
        (http("POST", "/notes", text(9000), ana), "REST over its own limit"),
        (op("note.put", text(100_000), ana), "/op over every limit"),
    ]:
        same(a.status, 413, what)
    same(rows(), before, "what big requests wrote")
    same(http("POST", "/notes", text(5000), ana).status, 200, "REST under its own limit")


def live(ana, bo):
    for token in (None, "0" * 64, "metrics-token"):
        same(Live(token).status, 401, f"the live channel with {token}")
    a, b = Live(ana), Live(bo)
    same((a.status, b.status), (101, 101), "the live channel")
    for conn, name in ((a, "ana"), (b, "bo")):
        conn.send({"op": "watch"})
        same(conn.read(), {"type": "you", "name": name}, f"{name}'s command")
    a.send({"op": "watch", "_caller": "bo"})
    same((a.read() or {}).get("type"), "error", "a command that names its caller")
    a.send({"op": "note.wipe"})
    same((a.read() or {}).get("code"), "invalid_command", "an operators' op as a command")
    op("note.put", {"text": "third"}, ana)
    same((a.read(), b.read(0.3)), ({"type": "note"}, None), "a notice to Ana")

    # A revoked credential opens nothing, and what it had opened closes.
    second = Live(ana)
    same(op("user.logout", {}, ana).status, 200, "logout")
    same(op("note.put", {"text": "x"}, ana).status, 401, "a call after the logout")
    same(Live(ana).status, 401, "the live channel after the logout")
    same([c.read() for c in (a, second)], [("closed", 1008)] * 2, "Ana's connections after the logout")
    b.send({"op": "watch"})
    same(b.read(), {"type": "you", "name": "bo"}, "Bo's connection after Ana's logout")


def main():
    binary, transport = os.path.abspath(sys.argv[1]), sys.argv[2]
    with tempfile.TemporaryDirectory() as tmp:
        os.chdir(tmp)
        env = {k: v for k, v in os.environ.items() if k != "AGENT_CONTRACT_AUTO_APPROVE"}
        with open("log", "w") as log:
            server = subprocess.Popen([binary, "serve", "--transport", transport], env=env, stdout=log, stderr=log)
        try:
            for _ in range(500):
                try:
                    http("GET", "/llms.txt")
                    break
                except OSError:
                    time.sleep(0.01)
            ana, bo = users()
            note = op("note.put", {"text": "first"}, ana).json["data"]["id"]
            same(http("GET", f"/notes/{note}", who=ana).json.get("text"), "first", "Ana's note")
            same([op("note.hello", {}, w).json["data"]["hello"] for w in (ana, bo, None)], ["ana", "bo", None], "who calls")
            refused(ana, bo, note)
            wait = documents(ana, bo, note)
            operators(binary, ana, wait)
            site()
            origins(ana, transport)
            limits(ana)
            live(ana, bo)
            log = pathlib.Path("log").read_text()
            check(ana not in log and bo not in log, "the log holds a token")
        finally:
            server.kill()
            server.wait()
        os.chdir("/")
    for f in failures:
        print(f"FAIL {f}")
    print(f"access ({transport}): " + (f"{len(failures)} failures" if failures else "ok"))
    sys.exit(1 if failures else 0)


if __name__ == "__main__":
    main()
