set shell := ["bash", "-euo", "pipefail", "-c"]

# agent-contract suite (github.com/aoprisan/agents-web-framework) v0.3.0 (PR head), pinned by its commit
contract_rev := "f0e0f46c06e7aad2a0a6b6ee35aaf56953ac8db0"

default: check test

check:
    zig build
    zig fmt --check build.zig src examples
    ./zig-out/bin/bifrost check

# The same diagnostics as JSON lines {"file","line","col","rule","message","fix"}
check-json:
    zig build
    ./zig-out/bin/bifrost check --json

test:
    zig build test --summary all

# The test suite on 8 simulation seeds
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
conformance:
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
    (cd "$dir" && AGENT_CONTRACT_AUTO_APPROVE=1 exec "$OLDPWD/zig-out/bin/invoicing" serve) & pid=$!
    trap 'kill $pid 2>/dev/null; rm -rf "$dir"' EXIT
    for _ in $(seq 50); do curl -sf http://localhost:8080/llms.txt >/dev/null && break; sleep 0.1; done
    hurl --test --variable base=http://localhost:8080 --variable run_id=$(date +%s%N) .contract/tests/*.hurl
