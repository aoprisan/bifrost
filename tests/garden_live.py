#!/usr/bin/env python3
"""End to end on a running shared garden (examples/garden): the page, the live channel
and people doing the same thing at the same moment. Standard library only.

usage: garden_live.py http://localhost:8787 ORGANISER_CODE   (a fresh database)
"""
import base64, json, os, socket, sys, threading, urllib.error, urllib.request

BASE = sys.argv[1]
HOST, PORT = BASE.split("//")[1].split(":")[0], int(BASE.rsplit(":", 1)[1])
CODE = sys.argv[2]
NOPROXY = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def call(method, path, body=None, token=None):
    req = urllib.request.Request(BASE + path, method=method, data=None if body is None else json.dumps(body).encode())
    req.add_header("Content-Type", "application/json")
    if token:
        req.add_header("Authorization", "Bearer " + token)
    try:
        with NOPROXY.open(req) as r:
            return r.status, json.loads(r.read() or b"null")
    except urllib.error.HTTPError as e:
        return e.code, json.loads(e.read() or b"null")


def ws_open(path):
    s = socket.create_connection((HOST, PORT), timeout=5)
    key = base64.b64encode(os.urandom(16)).decode()
    s.sendall((f"GET {path} HTTP/1.1\r\nHost: {HOST}\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
               f"Sec-WebSocket-Key: {key}\r\nSec-WebSocket-Version: 13\r\n\r\n").encode())
    head = b""
    while b"\r\n\r\n" not in head:
        chunk = s.recv(1)
        if not chunk:
            break
        head += chunk
    status = int(head.split(b" ", 2)[1])
    return s, status


def ws_read(s):
    """The next text message (pings are skipped)."""
    while True:
        b0, b1 = s.recv(1)[0], s.recv(1)[0]
        n = b1 & 0x7F
        if n == 126:
            n = int.from_bytes(recv_exact(s, 2), "big")
        elif n == 127:
            n = int.from_bytes(recv_exact(s, 8), "big")
        data = recv_exact(s, n)
        if b0 & 0x0F == 1:
            return json.loads(data)


def recv_exact(s, n):
    out = b""
    while len(out) < n:
        out += s.recv(n - len(out))
    return out


def check(cond, what):
    if not cond:
        sys.exit(f"garden_live: FAILED: {what}")
    print(f"ok  {what}")


def join(code, name):
    st, r = call("POST", "/api/join", {"code": code, "name": name})
    check(st == 200, f"{name} joins with an invitation")
    return r["token"]


def invited(name):
    st, r = call("POST", "/api/invites", {}, ana)
    check(st == 201, f"Ana invites {name}")
    return join(r["code"], name)


def at_once(calls):
    """Every call from its own thread; the statuses, sorted."""
    got = []
    threads = [threading.Thread(target=lambda c=c: got.append(call(*c)[0])) for c in calls]
    [t.start() for t in threads]
    [t.join() for t in threads]
    return sorted(got)


with NOPROXY.open(BASE + "/") as r:
    page = r.read().decode()
    check("text/html" in r.headers["Content-Type"] and "/app.js" in page, "the page is at the root")
with NOPROXY.open(BASE + "/app.js") as r:
    check("javascript" in r.headers["Content-Type"], "its script is served")
check(call("GET", "/api/beds")[0] == 401, "strangers see no beds")

ana = join(CODE, "Ana")
bo, cy = invited("Bo"), invited("Cy")
_, refused = ws_open("/api/live")
check(refused == 401, "no token: the socket is refused (401)")
sa, st = ws_open(f"/api/live?token={ana}")
check(st == 101, "Ana's socket opens (101)")
check(ws_read(sa) == {"type": "hello", "online": 1}, "hello says who is here")
check(ws_read(sa) == {"type": "online", "online": 1}, "Ana hears her own arrival")
sb, st = ws_open(f"/api/live?token={bo}")
check(ws_read(sa) == {"type": "online", "online": 2}, "Ana hears Bo arrive")
check(call("GET", "/api/health")[1] == {"ok": True, "online": 2}, "health counts the sockets")
check([ws_read(sb)["type"], ws_read(sb)["type"]] == ["hello", "online"], "Bo is greeted")

check(call("POST", "/api/beds", {"label": "A1"}, ana)[0] == 201, "Ana adds a bed")
check(ws_read(sa) == ws_read(sb) == {"type": "beds"}, "both hear of it")
check(at_once([("POST", "/api/beds/A1/claim", None, t) for t in (bo, cy) * 4]) == [200] + [409] * 7, "eight claims at once: one gets the bed")
check(ws_read(sa) == ws_read(sb) == {"type": "beds"}, "one change is announced")
check(at_once([("POST", "/api/beds/A1/water", None, t) for t in (ana, bo, cy)]) == [200, 409, 409], "three waterings at once: it is watered once")
check(ws_read(sa) == ws_read(sb) == {"type": "beds"}, "and announced once")
st, seed = call("POST", "/api/seeds", {"name": "Basil", "packets": 3}, cy)
check(ws_read(sa) == ws_read(sb) == {"type": "seeds"}, "seeds on the shelf are announced")
check(at_once([("POST", f"/api/seeds/{seed['id']}/take", {}, t) for t in (ana, bo) * 3]) == [200] * 3 + [404] * 3, "six people, three packets: three get one")
check([ws_read(sb)["type"] for _ in range(3)] == ["seeds"] * 3, "each packet taken is announced")

st, me = call("GET", "/api/me", None, bo)
check(call("DELETE", "/api/members/" + me["member"]["id"], None, ana)[0] == 200, "Ana removes Bo")
check(call("GET", "/api/beds", None, bo)[0] == 401, "Bo's token stops working")
sb.settimeout(5)
b0 = 1
while b0 & 0x0F == 1:  # what was sent before, then the close frame
    b0, b1 = recv_exact(sb, 2)
    data = recv_exact(sb, b1 & 0x7F)
check(b0 & 0x0F == 8 and int.from_bytes(data[:2], "big") == 1008, "and the server closes Bo's socket (1008)")
print("garden_live: all passed")
