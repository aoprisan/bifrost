#!/usr/bin/env python3
"""A few calls against the invoicing example, also on Windows: answers, retries, a second
server on the same database, a kill and a restart. Standard library only.

usage: smoke.py INVOICING_BINARY TRANSPORT
"""
import json, os, subprocess, sys, tempfile, time, urllib.error, urllib.request

BIN, TRANSPORT = os.path.abspath(sys.argv[1]), sys.argv[2]
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


def request(path, body=None, key=None):
    req = urllib.request.Request("http://127.0.0.1:8080" + path, None if body is None else json.dumps(body).encode())
    if key:
        req.add_header("Idempotency-Key", key)
    try:
        res = opener.open(req, timeout=10)
    except urllib.error.HTTPError as e:
        res = e
    return res.status, json.loads(res.read())


def start(cwd, log):
    p = subprocess.Popen([BIN, "serve", "--transport", TRANSPORT], cwd=cwd, stderr=log)
    for _ in range(200):
        try:
            assert request("/_agent/health")[0] == 200
            return p
        except OSError:
            if p.poll() is not None:
                break
            time.sleep(0.05)
    p.kill()
    p.wait()
    log.seek(0)
    sys.exit(f"smoke ({TRANSPORT}): the server does not start (exit {p.returncode})\n{log.read()}")


def check(ok, what, got):
    if not ok:
        raise SystemExit(f"smoke ({TRANSPORT}): {what}: {got}")


with tempfile.TemporaryDirectory(ignore_cleanup_errors=True) as tmp, open(os.path.join(tmp, "log"), "w+") as log:
    server = start(tmp, log)
    try:
        body = {"name": "Ana SRL", "currency": "EUR"}
        status, first = request("/op/customer.create", body, "k1")
        check(status == 200 and first["ok"], "a write", first)
        for n in range(200):
            res = request("/op/customer.create", {"name": f"c{n}", "currency": "EUR"}, f"n{n}")
            check(res[0] == 200, "many writes", res)
        res = request("/op/customer.create", {"name": "x", "currency": "EUR"}, "k1")
        check(res[1]["error"]["code"] == "idempotency_key_reused", "a reused key", res)
        second = subprocess.run([BIN, "serve", "--transport", TRANSPORT], cwd=tmp, capture_output=True, text=True, timeout=30)
        check(second.returncode != 0, "a second server on the database", second)
        shell = subprocess.run([BIN, "approvals"], cwd=tmp, capture_output=True, text=True, timeout=30)
        check(shell.returncode == 0, "a command beside the server", shell)
        server.kill()
        server.wait()
        server = start(tmp, log)
        again = request("/op/customer.create", body, "k1")
        check(again[0] == 200 and again[1]["data"] == first["data"], "a retry after a kill", again)
    finally:
        server.kill()
        server.wait()
print(f"smoke ({TRANSPORT}): writes, retries, one server per database, a kill and a restart ok")
