# A shared garden

`examples/garden` is a whole app on bifrost: a community garden's members, beds, watering, seed
shelf and noticeboard, with the web page people use, in one program and one SQLite file.

It answers three questions a garden with many hands has: who has which bed, which beds need
water today and has somebody just done it, and which seeds are there to share.

## Try it

```bash
zig build
```

```bash
./zig-out/bin/garden call garden.open '{"name":"Elm Street"}'
```

```bash
./zig-out/bin/garden serve
```

The first call prints `organiser_code`. Open http://localhost:8787/#join=CODE with it, add beds,
and use **Invite a member** for everyone else. `just garden` runs the end-to-end test on a fresh
server (`just garden std_io` on the other transport).

## Rules

| What | Rule |
| --- | --- |
| Joining | Only with an invitation: ten random characters, one use, 14 days. Without one, a visitor gets the page and the list of ops, and nothing about the garden but how many are online. |
| Organisers | Add beds, invite, import seeds, and can plant or free any bed, take any note down and remove any member. The last one cannot leave. |
| A lost phone | An organiser makes a new sign-in code for the member. Their old devices are signed out. If no organiser can sign in, run `garden.open` again. |
| Beds | One holder each, three per member. Labels are what is painted on the bed (`A3`). |
| Watering | A held bed is dry when nobody has watered it for its number of days. Anyone may water it; one watered in the last 12 hours answers 409 with who did it. |
| Seeds | Nobody takes more packets than there are. A spreadsheet goes in whole or not at all. |
| Leaving | Frees the member's beds and ends their token. Their notes and seeds stay, without a name. |

## Routes

Every route is also an op at `/op/{name}` and an MCP tool, so a member's agent can do what the
member can, with the member's token.

| Route | Op |
| --- | --- |
| `GET /api/health` | `garden.health` |
| `POST /api/join` | `member.join` |
| `GET`, `PATCH /api/me` | `member.me`, `member.update` |
| `GET /api/members`, `DELETE /api/members/{id}` | `member.list`, `member.remove` |
| `POST /api/invites` | `invite.create` |
| `GET`, `POST /api/beds` | `bed.list` (`?dry=true`), `bed.add` |
| `POST /api/beds/{id}/claim`, `/release`, `/water` | `bed.claim`, `bed.release`, `bed.water` |
| `PUT /api/beds/{id}/planting` | `bed.plant`: the body is the planting |
| `GET`, `POST /api/seeds`, `POST /api/seeds/{id}/take` | `seed.list`, `seed.give`, `seed.take` |
| `POST /api/seeds/import` | `seed.import`: the body is a CSV file |
| `GET`, `POST /api/notices`, `DELETE /api/notices/{id}` | `notice.list`, `notice.post`, `notice.remove` |
| `GET /api/live?token=` | WebSocket: who is here, and what changed (`beds`, `seeds`, `notices`, `members`) |

Names, contacts, seeds and notes are people's own words and are sent as `{"untrusted": "..."}`.
The page sends an `Idempotency-Key` with every change and repeats it when an answer is lost.

## Run it for real

| Variable | Default | |
| --- | --- | --- |
| `GARDEN_DB` | `garden.db` | The database file |
| `GARDEN_ADDRESS`, `GARDEN_PORT` | `127.0.0.1`, `8787` | Where it listens |
| `GARDEN_URL` | | The address people use |
| `GARDEN_METRICS_TOKEN` | | Serves metrics when set |

Put a proxy with HTTPS in front: tokens travel with every request. The service file, the proxy,
backups and restore are in [deployment.md](deployment.md). Members' names and contacts are
personal data: tell them who runs the server, and delete old backups.

## What it does not do yet

- Reminders: nobody is told that a bed is dry unless they open the page.
- Weather: rain does not count as watering.
- One garden per server, in English.
