#!/usr/bin/env python3
"""Databases written by released versions, opened by this one (tests/fixtures/*.sql), and a
rehearsal of docs/deployment.md, "Back up and restore". Standard library only.

usage: upgrade.py check BIN_DIR TRANSPORT      the binaries of `zig build`
       upgrade.py record OLD_INVOICING VERSION writes tests/fixtures/VERSION.sql and .json

`record` runs the invoicing example of the release and kills it with a job unfinished. The
.json holds every call it made with its answer; `check` compares. Ports 8080 and 8090.
"""
import json, os, pathlib, sqlite3, subprocess, sys, tempfile, time, urllib.error, urllib.request

FIXTURES = pathlib.Path(__file__).resolve().parent / "fixtures"
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))


class App:
    def __init__(self, binary, cwd, *args, port=8080, ready="/llms.txt", **env):
        self.binary, self.cwd, self.args, self.port, self.ready = os.path.abspath(binary), str(cwd), args, port, ready
        self.env = {k: v for k, v in os.environ.items() if k != "AGENT_CONTRACT_AUTO_APPROVE"} | env

    def start(self):
        self.p = subprocess.Popen([self.binary, "serve", *self.args], cwd=self.cwd, env=self.env, stdout=subprocess.DEVNULL, stderr=open(f"{self.cwd}/log", "a"))
        for _ in range(500):
            try:
                self.get(self.ready)
                return self
            except OSError:
                time.sleep(0.01)
        sys.exit(f"{self.binary} does not start\n" + open(f"{self.cwd}/log").read())

    def stop(self):
        self.p.terminate()
        assert self.p.wait(10) == 0, "exit status"

    def kill(self):
        self.p.kill()
        self.p.wait()

    def get(self, path, body=None, key=None):
        """(status, text, whether it was replayed)"""
        req = urllib.request.Request(f"http://127.0.0.1:{self.port}{path}", None if body is None else json.dumps(body).encode())
        if key:
            req.add_header("Idempotency-Key", key)
        try:
            res = opener.open(req, timeout=20)
        except urllib.error.HTTPError as e:
            res = e
        return res.status, res.read().decode(), res.headers.get("Idempotent-Replayed") == "true"

    def op(self, path, body, key=None):
        status, text, _ = self.get(f"/op/{path}", body, key)
        return status, json.loads(text)

    def doc(self, url):
        return json.loads(self.get(url)[1])

    def approvals(self, *args):
        return subprocess.run([self.binary, "approvals", *args], cwd=self.cwd, env=self.env, capture_output=True, text=True, timeout=30)


# ---- record ----

def record(binary, version):
    with tempfile.TemporaryDirectory() as tmp:
        app = App(binary, tmp).start()
        try:
            recording(app, tmp, version)
        finally:
            app.kill()


def recording(app, tmp, version):
    calls = []

    def call(path, body, key=None):
        status, answer = app.op(path, body, key)
        calls.append({"path": path, "body": body, "key": key, "status": status, "answer": answer})
        return answer

    def decide(answer, how):
        url = answer["approval"]
        done = app.approvals(how, url.rsplit("/", 1)[1], "--reason", "for the fixture")
        assert done.returncode == 0, done
        return url

    acme = call("customer.create", {"name": "Acme SRL", "currency": "EUR", "vat_code": "RO1"}, "c1")["data"]["customer_id"]
    call("customer.create", {"name": "Bëta", "currency": "RON"}, "c2")
    lines = lambda n: [{"description": f"Work {n}", "amount_cents": 100 * n}]
    ids = [call("invoice.create", {"customer_id": acme, "lines": lines(n)}, f"i{n}")["data"]["invoice_id"] for n in (1, 2, 3)]
    approvals = {
        "approved": decide(app.op("invoice.issue", {"invoice_id": ids[0]}, "issue1")[1], "approve"),
        "rejected": decide(app.op("invoice.delete", {"invoice_id": ids[1]}, "del1")[1], "reject"),
        "pending": app.op("invoice.issue", {"invoice_id": ids[2]}, "issue3")[1]["approval"],
    }
    call("invoice.issue", {"invoice_id": ids[0]}, "issue1")  # its answer, now that it ran
    call("invoice.send", {"invoice_id": ids[0], "to": "a@example.com"}, "send1")

    def plan(n):
        body, key = {"customer_id": acme, "lines": lines(n)}, f"p{n}"
        answer = app.op("invoice.create?mode=plan", body, key)[1]
        return {"key": key, "token": answer["plan"]["commit_token"], "id": answer["data"]["invoice_id"], "body": body}

    used, waiting = plan(4), plan(5)
    assert app.op("invoice.create/commit", {"commit_token": used["token"]}, used["key"])[0] == 200

    done = app.op("invoice.totals", {"customer_id": acme}, "j1")[1]["job"]
    while app.doc(done)["status"] != "succeeded":
        time.sleep(0.01)
    reads = {}
    for path, body in [("invoice.get", {"invoice_id": i}) for i in ids] + [("invoice.list", {}), ("customer.search", {"query": "Acme"})]:
        reads[json.dumps([path, body])] = app.op(path, body)[1]["data"]
    docs = {url: app.doc(url) for url in [done, *approvals.values()]}

    db = f"{tmp}/invoicing.sqlite"
    db = db if os.path.exists(db) else str(next(pathlib.Path(tmp).glob("*.sqlite")))
    for n in range(200):  # until one is caught before it ran
        job = app.op("invoice.totals", {"customer_id": acme}, f"cut{n}")[1]["job"]
        app.kill()
        con = sqlite3.connect(db)
        left = con.execute("SELECT id FROM jobs WHERE status IN ('queued', 'running')").fetchall()
        if left:
            break
        con.close()
        app.start()
    else:
        sys.exit("every job ran before the kill")
    FIXTURES.mkdir(exist_ok=True)
    (FIXTURES / f"{version}.sql").write_text("\n".join(con.iterdump()) + "\n")
    facts = {
        "database": os.path.basename(db), "recorded_ns": time.time_ns(), "calls": calls, "reads": reads, "documents": docs,
        "approvals": approvals, "used_plan": used, "waiting_plan": waiting, "job_done": done, "job_left": job, "invoices": ids,
    }
    (FIXTURES / f"{version}.json").write_text(json.dumps(facts, indent=1, ensure_ascii=False) + "\n")
    print(f"{version}: {len(calls)} calls, job left {left}")


# ---- check ----

def same(got, want, what):
    if got != want:
        raise AssertionError(f"{what}:\n  got  {json.dumps(got)[:600]}\n  want {json.dumps(want)[:600]}")


def untraced(answer):
    return {k: v for k, v in answer.items() if k != "trace"}


def load(facts, sql, path):
    """The fixture as a file, its times moved so that it was recorded just now: approvals
    expire after a day, plans after minutes and calls after 30 days."""
    con = sqlite3.connect(path)
    con.executescript(sql)
    con.execute("PRAGMA journal_mode = WAL")
    moved = time.time_ns() - facts["recorded_ns"]
    for (table,) in con.execute("SELECT name FROM sqlite_master WHERE type = 'table'").fetchall():
        for column in [c[1] for c in con.execute(f"PRAGMA table_info({table})")]:
            if column.endswith("_ns"):
                con.execute(f"UPDATE {table} SET {column} = {column} + ? WHERE {column} > 0", (moved,))
    con.commit()
    con.close()


def records(path):
    con = sqlite3.connect(path)
    try:
        return con.execute("SELECT tbl, id, version, body FROM records ORDER BY tbl, id").fetchall()
    finally:
        con.close()


def as_recorded(app, facts):
    """What a caller of the old version still finds."""
    for c in facts["calls"]:
        status, text, replayed = app.get(f"/op/{c['path']}", c["body"], c["key"])
        same((status, untraced(json.loads(text)), replayed), (c["status"], untraced(c["answer"]), True), f"retry of {c['key']}")
        status, text, _ = app.get(f"/_agent/trace/{c['answer']['trace']}")
        same((status, json.loads(text)["op"]), (200, c["path"]), f"trace of {c['key']}")
    for call, data in facts["reads"].items():
        path, body = json.loads(call)
        same(app.op(path, body)[1]["data"], data, call)
    for url, doc in facts["documents"].items():
        # Its times moved with the fixture's.
        times = ("requested_at", "expires_at", "decided_at", "created_at", "updated_at")
        plain = lambda d: {k: v for k, v in d.items() if k not in times}
        got = app.doc(url)
        same(plain(got), plain(doc), url)
        same(sorted(got), sorted(doc), f"members of {url}")


def check(bins, transport):
    versions = sorted(p.stem for p in FIXTURES.glob("*.sql"))
    assert versions, "no fixtures"
    for version in versions:
        facts = json.loads((FIXTURES / f"{version}.json").read_text())
        with tempfile.TemporaryDirectory() as tmp:
            db = f"{tmp}/{facts['database']}"
            load(facts, (FIXTURES / f"{version}.sql").read_text(), db)
            before = records(db)
            app = App(f"{bins}/invoicing", tmp, "--transport", transport)
            try:
                rehearse(app, facts, db, before, tmp)
            except (AssertionError, KeyError, ValueError) as e:
                sys.exit(f"upgrade ({transport}): {version}: {type(e).__name__}: {e}\n" + open(f"{tmp}/log").read())
            finally:
                app.kill()
        print(f"upgrade ({transport}): {version}: opened three times, finished, backed up and restored")
    memory(bins, transport)


def rehearse(app, facts, db, before, tmp):
    for _ in range(3):
        app.start()
        as_recorded(app, facts)
        app.stop()
        same(records(db), before, "records after a restart")

    # What was under way ends.
    app.start()
    end = time.time() + 5
    while app.doc(facts["job_left"])["status"] in ("queued", "running") and time.time() < end:
        time.sleep(0.01)
    same(app.doc(facts["job_left"])["status"], "succeeded", "the job left behind")
    same(app.doc(facts["job_left"])["response"]["data"], app.doc(facts["job_done"])["response"]["data"], "its answer")
    used = facts["used_plan"]
    status, text, replayed = app.get("/op/invoice.create/commit", {"commit_token": used["token"]}, used["key"])
    same((status, json.loads(text)["data"]["invoice_id"], replayed), (200, used["id"], True), "a used plan's commit, again")
    app.stop()

    # Back up (sqlite3's .backup is this call), go on, restore.
    backup = f"{tmp}/backup.sqlite"
    src, dst = sqlite3.connect(db), sqlite3.connect(backup)
    src.backup(dst)
    src.close(), dst.close()
    app.start()

    def go_on():
        plan = facts["waiting_plan"]
        status, answer = app.op("invoice.create/commit", {"commit_token": plan["token"]}, plan["key"])
        same((status, answer.get("data", {}).get("invoice_id")), (200, plan["id"]), "the waiting plan's commit")
        url = facts["approvals"]["pending"]
        done = app.approvals("approve", url.rsplit("/", 1)[1])
        same((done.returncode, app.doc(url)["status"]), (0, "approved"), "the pending approval " + done.stderr)
        body = {"invoice_id": facts["invoices"][2]}
        status, answer = app.op("invoice.issue", body, "issue3")
        same((status, app.op("invoice.get", body)[1]["data"]["status"]), (200, "issued"), "the approved call")
        return plan["id"], answer["data"]["number"]

    first = go_on()
    late = app.op("customer.create", {"name": "After the backup", "currency": "EUR"}, "late")[1]["data"]
    app.kill()  # its write-ahead log stays behind
    after = records(db)
    assert after != before, "nothing was written after the backup"

    os.mkdir(f"{tmp}/aside")
    for end in ("", "-wal", "-shm"):
        if os.path.exists(db + end):
            os.rename(db + end, f"{tmp}/aside/{os.path.basename(db)}{end}")
    os.rename(backup, db)
    app.start()
    as_recorded(app, facts)
    same(records(db), before, "restored records")
    # Calls made after the backup are gone; the same ones do the same again.
    same(go_on(), first, "the calls after the backup, again")
    status, text, replayed = app.get("/op/customer.create", {"name": "After the backup", "currency": "EUR"}, "late")
    same((json.loads(text)["data"], replayed), (late, False), "a late call, again")
    same([r[:3] for r in records(db)], [r[:3] for r in after], "versions after the same calls")
    app.stop()


def memory(bins, transport):
    """Records in memory are served, but neither in the database nor in its backup."""
    root = pathlib.Path(__file__).resolve().parent.parent
    with tempfile.TemporaryDirectory() as tmp:
        env = {"QUOTES_CONFIG": str(root / "examples/quotes/quotes.zon"), "QUOTES_SERVER__DB": f"{tmp}/quotes.sqlite"}
        app = App(f"{bins}/quotes", tmp, "--transport", transport, port=8090, ready="/health", **env)
        source = subprocess.Popen([app.binary, "source"], cwd=tmp, env=app.env, stderr=subprocess.DEVNULL)
        try:
            quoted = lambda: [q["symbol"] for q in json.loads(app.get("/api/v1/quotes")[1]) if q["updated_at"]]
            app.start()
            end = time.time() + 10
            while time.time() < end and not quoted():
                time.sleep(0.05)
            served = quoted()
            source.kill()
            source.wait()
            app.stop()
            kept = {r[0] for r in records(f"{tmp}/quotes.sqlite")}
            app.start()
            again = quoted()
            assert served and not again and "quote" not in kept, f"served {served}, kept {kept}, after the restart {again}"
        finally:
            source.kill()
            app.kill()
    print(f"upgrade ({transport}): records in memory end with the server")


if __name__ == "__main__":
    if sys.argv[1] == "record":
        record(sys.argv[2], sys.argv[3])
    else:
        check(sys.argv[2], sys.argv[3])
