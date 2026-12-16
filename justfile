set shell := ["bash", "-euo", "pipefail", "-c"]

contract_tag := "main"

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

# Fetch the agent-contract suite and run it against the example app
conformance:
    rm -rf .contract && git clone --depth 1 --branch {{contract_tag}} https://github.com/aoprisan/agent-contract .contract
    zig build -Doptimize=ReleaseSafe
    rm -f app.sqlite app.sqlite-wal app.sqlite-shm
    AGENT_CONTRACT_AUTO_APPROVE=1 ./zig-out/bin/invoicing & echo $! > .example.pid
    sleep 1
    hurl --test --variable base=http://localhost:8080 --variable run_id=$(date +%s%N) .contract/tests/*.hurl; status=$?; kill $(cat .example.pid); exit $status
