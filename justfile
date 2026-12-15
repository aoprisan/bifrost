set shell := ["bash", "-euo", "pipefail", "-c"]

contract_tag := "main"

default: check test

check:
    zig build
    zig fmt --check build.zig src examples

test:
    zig build test --summary all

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
