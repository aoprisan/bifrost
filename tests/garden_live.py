#!/usr/bin/env python3
"""End to end on a running garden server (examples/garden): the live channel.

Registers two gardeners, opens Ana's WebSocket at /v1/live?token=..., and checks
what the Rust server would say: hello with the count online, a refused socket
without a token, then "market" when an offer goes up and "inbox" to Ana alone when
Bo buys it. Standard library only (no WebSocket package).

usage: garden_live.py http://localhost:8787
"""
import base64, json, os, socket, sys, urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8787"
HOST, PORT = BASE.split("//")[1].split(":")[0], int(BASE.rsplit(":", 1)[1])
RUN = os.urandom(4).hex()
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


st, ana = call("POST", "/v1/gardeners", {"id": f"ana-{RUN}", "name": "Ana"})
check(st == 200 and len(ana["token"]) > 0, "Ana registers")
st, bo = call("POST", "/v1/gardeners", {"id": f"bo-{RUN}", "name": "Bo"})
check(st == 200, "Bo registers")

_, refused = ws_open("/v1/live")
check(refused == 401, "no token: the socket is refused (401)")

sa, st = ws_open(f"/v1/live?token={ana['token']}")
check(st == 101, "Ana's socket opens (101)")
hello = ws_read(sa)
check(hello["type"] == "hello" and hello["online"] >= 1, f"hello says who is online: {hello}")
n = hello["online"]
check(ws_read(sa) == {"type": "online", "online": n}, "Ana hears her own arrival, as from the Rust server")
sb, st = ws_open(f"/v1/live?token={bo['token']}")
check(st == 101, "Bo's socket opens")
got = ws_read(sa)
check(got == {"type": "online", "online": n + 1}, f"Ana hears Bo arrive: {got}")
_, health = call("GET", "/v1/health")
check(health["online"] == n + 1, f"health counts the sockets: {health['online']}")

st, offer = call("POST", "/v1/offers", {"seed": "basil", "count": 2, "price": 9}, ana["token"])
check(st == 200, "Ana posts an offer")
check(ws_read(sa) == {"type": "market"}, "Ana hears the market change")
check(ws_read(sb) == {"type": "hello", "online": n + 1}, "Bo's hello")
check(ws_read(sb) == {"type": "online", "online": n + 1}, "Bo hears his own arrival")
check(ws_read(sb) == {"type": "market"}, "Bo hears the market change")

st, sold = call("POST", f"/v1/offers/{offer['id']}/buy", None, bo["token"])
check(st == 200 and sold["state"] == "sold", "Bo buys it")
got = [ws_read(sa), ws_read(sa)]
check({"type": "market"} in got and {"type": "inbox"} in got, f"Ana hears market and her inbox: {got}")
check(ws_read(sb) == {"type": "market"}, "Bo hears only the market")
st, inbox = call("GET", "/v1/inbox", None, ana["token"])
check(len(inbox["sales"]) == 1, "the sale waits in Ana's inbox")
sb.close()
check(ws_read(sa)["type"] == "online", "Ana hears Bo leave")
print("garden_live: all passed")
