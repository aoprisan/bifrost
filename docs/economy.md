# A game's economy

`examples/economy` is a backend for a game: players with wallets and inventories, a catalogue,
recipes and jobs that finish later, budgets and rewards, and a log the game's server follows. It
serves the paths and JSON of the economy API of
[fehu-economy](https://github.com/aoprisan/fehu), a server written in Rust, so a game's client can
use either. galdr's `examples/economy` is the same backend in Roc.

```sh
zig build
./zig-out/bin/economy call world.open '{}'      # the operator's and the game server's keys
./zig-out/bin/economy serve                     # http://127.0.0.1:8788
```

Settings are environment variables: see `examples/economy/main.zig`.

## What must always hold

- **Money is conserved.** Amounts are whole cents. Only `account.deposit`, `account.withdraw` and the
  first `world.open` change how much exists. Everything else goes through `pay` in `model.zig`,
  which takes from one wallet what it gives another. `supply.get` adds the wallets up.
- **Goods are conserved.** Units come into being when they are bought or made, belong to a player,
  and end when they are consumed or go into a job. They keep their cost: what a job makes costs
  what went into it.
- **A call happens whole or not at all, and once.** A refusal in the middle of a job's start takes
  the payment back. A retry with the same `Idempotency-Key` gets the first answer. A reward is
  also paid once per `source`, the game's own name for what earned it, whatever the key.
- **The log is true.** A fact is written in the call that makes it so (`tell` in `model.zig`).

`world.reconcile` checks the first two from the records. The tests call it after 400 random calls.

## Who may do what

| Caller | May |
| --- | --- |
| anyone | read the catalogue, the recipes and the supply |
| a player (the key from `player.provision`) | see their own wallet, goods and jobs; pay, buy, use, start and cancel jobs |
| `game` | provision players, pay rewards, buy and use goods for a player, see wallets, follow the log |
| `operator` | everything |

## What it uses of bifrost

- A **scheduled op**, `job.settle`, delivers the jobs that are due once a second. A job that fell due
  while no server ran is delivered at the next start.
- **Indexes** find due jobs, a wallet's newest entries and a player's goods.
- **Credentials** for players, and `world.open` as an op that only the command line can call.

A plan (`?mode=plan`) of a call that writes to the log is stale as soon as another one does, because
both change the log's counter. On a busy server, commit it at once or make the call without a plan.

## What fehu-economy has and this does not

It lists goods with `POST /api/v1/economy/admin/goods` and mints with
`/admin/accounts/{id}/deposit`, where fehu has `/api/symbols` and `/api/accounts/{id}/deposit`.
A player's account, trader and wallet have one id, and ids are text. Refusals are
`application/problem+json` with fehu's `code` at the top level; a call without a key gets
`unauthorized` (fehu: `unauthenticated`), and a player provisioned for the first time 200 (fehu:
201). Not here: the stock market with its order books and merchants, simulated time (a job takes
seconds of the wall clock), world events that change yields, and scopes of service keys.

## The check

`just economy` starts the server on an empty database and runs `tests/economy.py`: the rules, 64
callers after the same five units, 600 random calls from a fixed seed, and two kills under writes,
after which every answered purchase must be there once. The answers to the random calls are
compared by a digest that fehu-economy's own answers gave. To compare the servers directly:

```sh
python3 tests/economy.py fehu=PATH bifrost=zig-out/bin/economy galdr=PATH
```

## How fast

Transfers per second, each answered only when it is on the disk: the median of three runs by turns,
on a shared machine with 4 cores that also ran the clients (2026-12-23). Runs differed by up to a
factor of 1.7, and fehu's single client by 2.8, so read them as sizes.

| Connections | fehu (Rust) | bifrost (Zig) | galdr (Roc) |
| --- | --- | --- | --- |
| 1 | 914 | 563 | 473 |
| 32 | 6,938 | 1,398 | 1,135 |
| 128 | 8,015 | 1,350 | 1,019 |

fehu keeps its state in memory and writes a journal. bifrost and galdr write six records per
transfer to SQLite, one call after another, with the answer kept for retries and a trace. They
need no replay at start-up, and any SQLite tool can read their data.
