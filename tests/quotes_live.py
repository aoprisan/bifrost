#!/usr/bin/env python3
"""End to end on a running quotes server (examples/quotes) and its fake source.

REST: tickers, quotes going fresh once the source speaks, 404s as `{"error": ...}`.
The stream at /api/v1/ws: status on connect, subscriptions and a snapshot for
`?symbols=`, quotes only for subscribed symbols, at most one per ticker per throttle
window, subscribe and unsubscribe commands, an error for an unknown symbol. Then the
source is stopped (its pid is the second argument): clients hear `disconnected` and
every quote goes stale. Standard library only.

usage: quotes_live.py http://localhost:8090 SOURCE_PID
"""
import base64, json, os, signal, socket, struct, sys, time, urllib.request

BASE = sys.argv[1] if len(sys.argv) > 1 else "http://localhost:8090"
SOURCE_PID = int(sys.argv[2]) if len(sys.argv) > 2 else 0
HOST, PORT = BASE.split("//")[1].split(":")[0], int(BASE.rsplit(":", 1)[1])
NOPROXY = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def get(path):
    try:
        with NOPROXY.open(BASE + path) as r:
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
    return s, int(head.split(b" ", 2)[1])


def ws_send(s, obj):
    data = json.dumps(obj).encode()
    mask = os.urandom(4)
    head = bytes([0x81])
    head += bytes([0x80 | len(data)]) if len(data) < 126 else bytes([0x80 | 126]) + struct.pack(">H", len(data))
    s.sendall(head + mask + bytes(b ^ mask[i % 4] for i, b in enumerate(data)))


def recv_exact(s, n):
    out = b""
    while len(out) < n:
        chunk = s.recv(n - len(out))
        if not chunk:
            raise ConnectionError("closed")
        out += chunk
    return out


def ws_read(s, timeout=5):
    """The next text message (pings skipped)."""
    s.settimeout(timeout)
    while True:
        b0, b1 = recv_exact(s, 2)
        n = b1 & 0x7F
        if n == 126:
            n = int.from_bytes(recv_exact(s, 2), "big")
        elif n == 127:
            n = int.from_bytes(recv_exact(s, 8), "big")
        data = recv_exact(s, n)
        if b0 & 0x0F == 1:
            return json.loads(data)


def read_until(s, pred, timeout=5):
    end = time.time() + timeout
    while time.time() < end:
        m = ws_read(s, max(0.1, end - time.time()))
        if pred(m):
            return m
    raise TimeoutError("no matching message")


def check(cond, what):
    if not cond:
        sys.exit(f"quotes_live: FAILED: {what}")
    print(f"ok  {what}")


st, tickers = get("/api/v1/tickers")
check(st == 200 and tickers == ["AAPL", "QQQ", "SPY"], f"tickers: {tickers}")
for _ in range(50):
    _, h = get("/health")
    if h["source"] == "connected":
        break
    time.sleep(0.1)
check(h["source"] == "connected", "the source task connected")
time.sleep(0.5)
st, quotes = get("/api/v1/quotes")
check(st == 200 and len(quotes) == 3 and not any(q["stale"] for q in quotes), "every quote is fresh")
st, q = get("/api/v1/quotes/aapl")
check(st == 200 and q["symbol"] == "AAPL" and q["last"] > 0 and q["updated_at"].endswith("Z"), f"one quote: {q}")
st, e = get("/api/v1/quotes/MSFT")
check(st == 404 and e["error"] == "unknown symbol: MSFT", f"unknown symbol: {e['error']}")
st, e = get("/api/v1/nowhere")
check(st == 404 and isinstance(e["error"], str), f"an unbound path: {e}")

a, st = ws_open("/api/v1/ws?symbols=AAPL")
check(st == 101, "a stream opens (101)")
check(ws_read(a) == {"type": "status", "source": "connected"}, "status on connect")
subs = ws_read(a)
check(subs == {"type": "subscriptions", "symbols": ["AAPL"]}, f"subscriptions: {subs}")
snap = ws_read(a)
check(snap["type"] == "snapshot" and snap["quotes"][0]["symbol"] == "AAPL", "a snapshot")
start, seen = time.time(), []
while time.time() - start < 1.2:
    m = ws_read(a)
    if m["type"] == "quote":
        seen.append(m["quote"]["symbol"])
check(set(seen) == {"AAPL"}, f"only AAPL quotes: {set(seen)}")
# Ticks come every 100 ms; the throttle (250 ms) lets at most ~5 through in 1.2 s.
check(2 <= len(seen) <= 7, f"throttled to one per window: {len(seen)} in 1.2 s")

ws_send(a, {"op": "subscribe", "symbols": ["spy"]})
subs = read_until(a, lambda m: m["type"] == "subscriptions")
check(subs["symbols"] == ["AAPL", "SPY"], f"subscribe: {subs}")
read_until(a, lambda m: m["type"] == "quote" and m["quote"]["symbol"] == "SPY")
check(True, "SPY quotes arrive")
ws_send(a, {"op": "unsubscribe", "symbols": ["AAPL"]})
subs = read_until(a, lambda m: m["type"] == "subscriptions")
check(subs["symbols"] == ["SPY"], f"unsubscribe: {subs}")
ws_send(a, {"op": "subscribe", "symbols": ["MSFT"]})
err = read_until(a, lambda m: m["type"] == "error")
check(err["error"] == "unknown symbol: MSFT", f"error: {err}")

if SOURCE_PID:
    os.kill(SOURCE_PID, signal.SIGTERM)
    m = read_until(a, lambda m: m["type"] == "status", timeout=10)
    check(m == {"type": "status", "source": "disconnected"}, "the source goes: clients hear it")
    _, quotes = get("/api/v1/quotes")
    check(all(q["stale"] for q in quotes), "every quote is stale")
print("quotes_live: all passed")
