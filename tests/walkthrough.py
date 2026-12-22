#!/usr/bin/env python3
"""README.md's "Getting started", followed to the letter in an empty directory.

    walkthrough.py [PACKAGE.tar.gz]

Runs the README's own commands and code against bifrost as packaged from this checkout
(or PACKAGE), then what docs/compatibility.md promises about the contract snapshot, the
generated AGENTS.md and an embedded site. Needs port 8080 and zig 0.17.
"""

import json, os, re, signal, subprocess, sys, tarfile, tempfile, time

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
README = open(f"{ROOT}/README.md").read()


def section(title):
    return README.split(f"\n## {title}\n", 1)[1].split("\n## ", 1)[0]


def blocks(text, lang):
    return [b.strip("\n") + "\n" for b in re.findall(rf"```{lang}\n(.*?)```", text, re.S)]


def sh(cmd, code=0):
    print(f"$ {cmd.splitlines()[0]}", flush=True)
    p = subprocess.run(["bash", "-euo", "pipefail", "-c", cmd], capture_output=True, text=True)
    if p.returncode != code:
        sys.exit(f"exit {p.returncode}, not {code}:\n{p.stdout}{p.stderr}")
    return p.stdout


def edit(path, *changes):
    text = open(path).read()
    for old, new in changes:
        if old not in text:
            sys.exit(f"{path} no longer has {old!r}")
        text = text.replace(old, new)
    open(path, "w").write(text)


def write(path, text):
    os.makedirs(os.path.dirname(path) or ".", exist_ok=True)
    open(path, "w").write(text)


class Server:
    """`zig build run` as the README starts it, until the block ends."""

    def __enter__(self):
        print("$ zig build run", flush=True)
        self.p = subprocess.Popen(["zig", "build", "run"], stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True, start_new_session=True)
        for _ in range(1200):
            if self.p.poll() is not None:
                sys.exit(self.p.stderr.read())
            if subprocess.run(["curl", "-sf", "localhost:8080/llms.txt"], capture_output=True).returncode == 0:
                return self
            time.sleep(0.1)
        self.__exit__()
        sys.exit("the app did not start")

    def __exit__(self, *_):
        os.killpg(self.p.pid, signal.SIGTERM)
        self.p.wait(30)


def check(what, ok, got=""):
    if not ok:
        sys.exit(f"FAIL {what}: {got}")
    print(f"ok   {what}")


def package(path):
    files = subprocess.check_output(["git", "ls-files", "-co", "--exclude-standard"], cwd=ROOT, text=True).split("\n")
    with tarfile.open(path, "w:gz") as t:
        for f in filter(None, files):
            if os.path.exists(f"{ROOT}/{f}"):
                t.add(f"{ROOT}/{f}", f"bifrost/{f}")
    return path


def main():
    start = section("Getting started")
    zig, bash = blocks(start, "zig"), blocks(start, "bash")
    find = lambda what: next(b for b in bash if what in b)
    curls = [b for b in bash if b.startswith("curl")]

    version = re.search(r'\.version = "(.*?)"', open(f"{ROOT}/build.zig.zon").read())[1]
    check("the README fetches this version", f"/v{version}.tar.gz" in find("zig fetch"), find("zig fetch"))

    with tempfile.TemporaryDirectory() as tmp:
        tar = os.path.abspath(sys.argv[1]) if len(sys.argv) > 1 else package(f"{tmp}/bifrost.tar.gz")
        os.mkdir(f"{tmp}/todo")
        os.chdir(f"{tmp}/todo")

        sh(find("zig init"))
        sh(re.sub(r"https://\S+", tar, find("zig fetch")))
        for name, text in zip(("build.zig", "main.zig", "ops.zig"), zig):
            write(name, text)
        sh(find("new op todo.add"))
        op = open("ops/todo_add.zig").read()
        i, j = op.index("pub const Op"), op.index('\ntest "')
        write("ops/todo_add.zig", op[:i] + zig[3] + op[j:])
        edit("ops/todo_add.zig", ("Op.Input{}", 'Op.Input{ .title = "milk" }'))
        edit("fixtures/todo_add.json", ('"input": {}', '"input": { "title": "milk" }'))
        sh(find("bifrost check --json"))
        sh(find("--sim"))

        with Server():
            add, plan, llms = (sh(c) for c in curls[:3])
            check("todo.add answers with an id", json.loads(add)["data"]["id"].startswith("todo_"), add)
            check("a retry gets the same id", json.loads(sh(curls[0]))["data"] == json.loads(add)["data"])
            check("plan mode returns a commit token", "commit_token" in plan, plan)
            check("llms.txt lists the op", "todo.add" in llms, llms)

        # The snapshot catches what would break callers, and lets the rest through.
        sh("zig build run -- contract > contract.json")
        diff = "zig build run -- contract > new.json && ./zig-out/bin/bifrost contract diff contract.json new.json"
        check("the same contract has no changes", sh(diff) == "")
        edit("ops/todo_add.zig", ("title: []const u8,\n        pub", "title: []const u8,\n        note: []const u8 = \"\",\n        pub"))
        check("an optional input is no breaking change", '"breaking":false' in sh(diff))
        edit("ops/todo_add.zig", (".Output = struct { id: []const u8 }", ".Output = struct { todo_id: []const u8 }"), ("return .{ .id =", "return .{ .todo_id ="))
        check("a renamed output is", '"breaking":true' in sh(diff, code=1))
        edit("ops/todo_add.zig", ('.name = "todo.add",', '.name = "todo.add",\n    .breaking = "id is now todo_id",'))
        check("until it is acknowledged", '"acknowledged":true' in sh(diff))

        guide = "zig build run -- agents-md --write AGENTS.md"
        sh(guide)
        first = open("AGENTS.md").read()
        check("AGENTS.md describes the op", "todo.add" in first, first)
        write("AGENTS.md", "# My notes\n\n" + first)
        sh(guide)
        check("writing it again keeps what is around it", open("AGENTS.md").read() == "# My notes\n\n" + first)

        # The route, a bound op, and a site.
        edit("ops/todo_add.zig", ('.name = "todo.add",', '.name = "todo.add",\n' + re.search(r"^ +\.http = .*\n", zig[4], re.M)[0]))
        sh("./zig-out/bin/" + re.search(r"`(bifrost new op todo\.get .*?)`", start)[1])
        site = blocks(section("Embed a browser app"), "zig")[0]
        edit("main.zig", ("        .info =", "\n".join("        " + l for l in site.splitlines()) + "\n        .info ="))
        write("web/index.html", "<!doctype html><title>Todo</title>")
        write("web/app.js", "")
        with Server():
            todo = sh(next(c for c in curls if "/todos" in c))
            check("the route answers with the output itself", "todo_id" in json.loads(todo), todo)
            check("the site is served", "<title>Todo" in sh("curl -s localhost:8080/ui"))
    print("walkthrough: ok")


main()
