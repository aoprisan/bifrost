set shell := ["bash", "-euo", "pipefail", "-c"]

# agent-contract suite (github.com/aoprisan/agents-web-framework) v0.3.0, pinned by its commit
contract_rev := "3c69e5be917de760de511c01ac7dd355260cf32e"

default: check test

check:
    zig build
    zig fmt --check build.zig src examples bench tests sim --exclude sim/norn/zig-pkg --exclude sim/norn/.zig-cache
    ./zig-out/bin/bifrost check

# The same diagnostics as JSON lines {"file","line","col","rule","message","fix"}
check-json:
    zig build
    ./zig-out/bin/bifrost check --json

test:
    zig build test --summary all

# The test suite on 8 simulation seeds
# A bifrost server and its clients in a norn world (sim/norn; NORN_SEED=0x... replays one seed)
test-norn:
    cd sim/norn && zig build test --summary all

test-sim:
    zig build
    ./zig-out/bin/bifrost test --json --sim --seeds 8

test-json:
    zig build
    ./zig-out/bin/bifrost test --json

# Regenerate the example's AGENTS.md section and contract snapshot
agents-md:
    zig build
    ./zig-out/bin/invoicing agents-md --write examples/invoicing/AGENTS.md

# Fail on breaking changes against the committed contract snapshot
contract-diff:
    zig build
    ./zig-out/bin/invoicing contract > zig-out/contract.json
    ./zig-out/bin/bifrost contract diff examples/invoicing/contract.json zig-out/contract.json

# Accept the current contract as the new snapshot (after contract-diff passes)
contract-snapshot:
    zig build
    ./zig-out/bin/invoicing contract | python3 -m json.tool --indent 2 > examples/invoicing/contract.json

# Generated files must match the declarations
drift: agents-md
    git diff --exit-code examples/invoicing/AGENTS.md

example:
    zig build run-example

# Fetch the pinned agent-contract suite and run it against the example app
# (`just conformance std_io` serves it on the std.Io transport)
conformance transport="httpz":
    #!/usr/bin/env bash
    set -euo pipefail
    if [ "$(git -C .contract rev-parse HEAD 2>/dev/null)" != "{{contract_rev}}" ]; then
      rm -rf .contract && git init -q .contract
      git -C .contract fetch -q --depth 1 https://github.com/aoprisan/agents-web-framework {{contract_rev}}
      git -C .contract checkout -q FETCH_HEAD
    fi
    zig build -Doptimize=ReleaseSafe
    # The suite needs a fresh server (03-cost spends the whole budget): refuse a busy port.
    if curl -sf http://localhost:8080/llms.txt >/dev/null; then echo "conformance: something already answers on :8080; stop it first" >&2; exit 1; fi
    dir=$(mktemp -d)
    (cd "$dir" && AGENT_CONTRACT_AUTO_APPROVE=1 exec "$OLDPWD/zig-out/bin/invoicing" serve --transport {{transport}}) & pid=$!
    trap 'kill $pid 2>/dev/null; rm -rf "$dir"' EXIT
    for _ in $(seq 50); do curl -sf http://localhost:8080/llms.txt >/dev/null && break; sleep 0.1; done
    hurl --test --variable base=http://localhost:8080 --variable run_id=$(date +%s%N) .contract/tests/*.hurl
    # REST bindings: an extension beyond the contract, on the same server.
    hurl --test --variable base=http://localhost:8080 --variable run_id=$(date +%s%N) tests/rest.hurl
    # The shared garden: invitations, body modes, a page and the live channel.
    kill $pid; wait $pid 2>/dev/null || true; trap - EXIT; rm -rf "$dir"
    just garden {{transport}}
    # The quotes example: app tasks, memory records, live topics, quiet reads, SIGTERM.
    just quotes {{transport}}
    # The economy: rules, races, a random walk whose answers fehu's gave, kills.
    just economy {{transport}}

# The shared garden (examples/garden) end to end on a fresh server on :8787: its page,
# invitations, races, the live WebSocket (`just garden std_io` on the std.Io transport)
garden transport="httpz":
    #!/usr/bin/env bash
    set -euo pipefail
    zig build
    if curl -sf --noproxy '*' http://localhost:8787/api/health >/dev/null; then echo "garden: something already answers on :8787; stop it first" >&2; exit 1; fi
    dir=$(mktemp -d)
    code=$(cd "$dir" && "$OLDPWD/zig-out/bin/garden" call garden.open '{"name":"Elm Street"}' | python3 -c 'import json,sys; print(json.load(sys.stdin)["data"]["organiser_code"])')
    (cd "$dir" && exec "$OLDPWD/zig-out/bin/garden" serve --transport {{transport}}) & pid=$!
    trap 'kill $pid 2>/dev/null; rm -rf "$dir"' EXIT
    for _ in $(seq 50); do curl -sf --noproxy '*' http://localhost:8787/api/health >/dev/null && break; sleep 0.1; done
    python3 tests/garden_live.py http://localhost:8787 "$code"

# The economy example (examples/economy) end to end on fresh databases on :8788
# (`just economy std_io` on the std.Io transport)
economy transport="httpz":
    zig build -Doptimize=ReleaseSafe
    TRANSPORT={{transport}} python3 tests/economy.py bifrost=zig-out/bin/economy

# The quotes example (examples/quotes) end to end: its fake source on :9100, the server
# on :8090, tests/quotes.hurl and tests/quotes_live.py (`just quotes std_io`)
quotes transport="httpz":
    #!/usr/bin/env bash
    set -euo pipefail
    zig build
    if curl -sf --noproxy '*' http://localhost:8090/health >/dev/null; then echo "quotes: something already answers on :8090; stop it first" >&2; exit 1; fi
    ./zig-out/bin/quotes source & src=$!
    ./zig-out/bin/quotes serve --transport {{transport}} & pid=$!
    trap 'kill $pid $src 2>/dev/null || true' EXIT
    for _ in $(seq 50); do curl -sf --noproxy '*' http://localhost:8090/health >/dev/null && break; sleep 0.1; done
    hurl --test --noproxy '*' --variable base=http://localhost:8090 tests/quotes.hurl
    python3 tests/quotes_live.py http://localhost:8090 $src
    # SIGTERM: the server stops cleanly (tasks stopped, sockets closed).
    kill -TERM $pid; for _ in $(seq 50); do kill -0 $pid 2>/dev/null || break; sleep 0.1; done
    if kill -0 $pid 2>/dev/null; then echo "quotes: still running 5 s after SIGTERM" >&2; exit 1; fi
    echo "quotes: stopped on SIGTERM"

# The REST bindings (tests/rest.hurl) against a fresh example app on :8080
# (`just rest std_io` serves it on the std.Io transport)
rest transport="httpz":
    #!/usr/bin/env bash
    set -euo pipefail
    zig build
    if curl -sf --noproxy '*' http://localhost:8080/llms.txt >/dev/null; then echo "rest: something already answers on :8080; stop it first" >&2; exit 1; fi
    dir=$(mktemp -d)
    (cd "$dir" && AGENT_CONTRACT_AUTO_APPROVE=1 exec "$OLDPWD/zig-out/bin/invoicing" serve --transport {{transport}}) & pid=$!
    trap 'kill $pid 2>/dev/null; rm -rf "$dir"' EXIT
    for _ in $(seq 50); do curl -sf --noproxy '*' http://localhost:8080/llms.txt >/dev/null && break; sleep 0.1; done
    hurl --test --noproxy '*' --variable base=http://localhost:8080 --variable run_id=$(date +%s%N) tests/rest.hurl

# Kill a server around its outside calls, in each way a call can run, and check that a
# restart leaves one charge and a true answer (tests/crash.py).
crash transport="httpz" port="8098":
    zig build crash --prefix zig-out/crash
    python3 tests/crash.py zig-out/crash/bin/crash {{transport}} {{port}}

# Pull the plug on a server under writes and look for every answered one on the disk
# (tests/power_loss.py). Linux, needs `cc`. Port 8099.
power-loss rounds="6":
    zig build bench -Doptimize=ReleaseSafe --prefix zig-out/bench
    python3 tests/power_loss.py zig-out/bench/bin/bench {{rounds}}

# Two users, an anonymous caller and an operator try what each may do (tests/access.py),
# on both transports, one after the other. Port 8097.
access:
    zig build access
    python3 tests/access.py zig-out/bin/access httpz
    python3 tests/access.py zig-out/bin/access std_io

# Open databases that released versions wrote, finish what was under way in them, and
# rehearse a backup and restore (tests/upgrade.py). Ports 8080 and 8090.
upgrade transport="httpz":
    zig build
    python3 tests/upgrade.py check zig-out/bin {{transport}}

# Latency at a fixed request rate, with and without slow outside calls (docs/bench.md)
bench transport="httpz" seconds="5":
    zig build bench -Doptimize=ReleaseSafe --prefix zig-out/bench
    python3 bench/load.py zig-out/bench/bin/bench {{transport}} {{seconds}}

# The target workload of docs/bench.md and the server's limits: 3 runs of 3 s per row, about
# 8 minutes. Run nothing else meanwhile.
bench-matrix transport="httpz" runs="3" seconds="3":
    zig build bench -Doptimize=ReleaseSafe --prefix zig-out/bench
    python3 bench/matrix.py zig-out/bench/bin/bench {{transport}} {{runs}} {{seconds}}

# Builds of the benchmark server against each other, by turns (bench/compare.py), e.g.
# `just bench-compare old/bench zig-out/bench/bin/bench --sync-ms 2`
bench-compare *args:
    python3 bench/compare.py {{args}}

# README.md's walkthrough in a fresh app, on bifrost as packaged from this checkout (port 8080)
walkthrough:
    python3 tests/walkthrough.py

# Which tools are installed, against the versions CI uses. Changes nothing.
doctor:
    #!/usr/bin/env bash
    set -uo pipefail
    missing=0
    tool() { # name, wanted version (a prefix), what needs it, required?, how to ask
        local have; have=$("${@:5}" 2>/dev/null | grep -oE '[0-9]+\.[0-9]+(\.[0-9]+)?' | head -1)
        local state=ok
        if [ -z "$have" ]; then state=missing; elif [[ "$have" != "$2"* ]]; then state="want $2"; fi
        [ "$state" = ok ] || [ "$4" = optional ] || missing=1
        printf '%-8s %-9s %-10s %s\n' "$1" "${have:--}" "$state" "$3"
    }
    tool zig 0.17. "everything (CI: 0.17.0 and 0.17.1)" required zig version
    tool python3 3. "crash, access, upgrade, walkthrough, garden, quotes, bench" required python3 --version
    tool curl "" "walkthrough" required curl --version
    tool git "" "conformance, drift" required git --version
    tool hurl 8.1. "conformance, rest, quotes" required hurl --version
    tool elm 0.19.1 "ledger only" optional elm --version
    exit $missing

# Build the optional Elm ledger and serve it at /ui.
ledger transport="httpz":
    cd examples/invoicing/web && elm make Main.elm --optimize --output=app.js
    zig build -Dledger=true
    ./zig-out/bin/invoicing serve --transport {{transport}}
