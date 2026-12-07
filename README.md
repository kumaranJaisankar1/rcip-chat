# Local Matrix chat server for RCIP

A private Matrix server (Synapse v1.166.0 + Postgres 16) that RCIP chat runs on, replacing Stream.
Federation is off: it does not talk to the public Matrix network.
Design and reasons: `rcip-ux/docs/adr/0002-chat-on-self-hosted-matrix.md`.

- [DEPLOYMENT.md](DEPLOYMENT.md): setting up SIT or production, reverse proxy, backups, upgrades.
- [INTEGRATION.md](INTEGRATION.md): how rcip-api and rcip-ux use the chat server, how to extend it,
  and how to use the same server for another application.

## Run

One command does everything: creates `.env` and `synapse-data/` with fresh secrets, starts the
server, creates RCIP's system user and the Ketesa admin login, runs the smoke test, and prints the
`RCIP_MATRIX_*` values for rcip-api's `.env`. Safe to run again; it keeps what already exists.

```bash
./setup.sh
```

After that, start and stop it with `docker compose up -d` and `docker compose down`.

Server: http://127.0.0.1:8008 · server name `chat.rcip.local`

## Connect RCIP

`rcip-api/.env`:

```
RCIP_MATRIX_URL=http://localhost:8008
RCIP_MATRIX_SERVER_NAME=chat.rcip.local
RCIP_MATRIX_AS_TOKEN=<as_token from synapse-data/rcip-appservice.yaml>
```

- `RCIP_MATRIX_SERVER_NAME` is a permanent **label** in every user id and room alias
  (`@rcip-42:chat.rcip.local`), not an address. Nothing connects to it.
- `RCIP_MATRIX_URL` is the **address** rcip-api uses to reach Synapse. Locally that is always
  `http://localhost:8008`, whatever server name you chose.
- `RCIP_MATRIX_PUBLIC_URL` is the address browsers use, when it differs from `RCIP_MATRIX_URL`
  (on a deployed server: the HTTPS address behind your reverse proxy).

For deployed values with examples, see "Server name vs. addresses" in [DEPLOYMENT.md](DEPLOYMENT.md).
rcip-ux needs no settings: it gets the address and a token from `GET /api/v1/chat/token`.

Test rcip-api's chat against this server:

```bash
cd ../rcip_project/rcip-api && export $(grep -E '^RCIP_MATRIX_' .env | xargs) && RCIP_MATRIX_IT=true ./mvnw test -Dtest=ChatMatrixIT
```

## Admin UI

Ketesa v1.5.2: http://localhost:8080. Sign in with `SYNAPSE_ADMIN_USER` and `SYNAPSE_ADMIN_PASSWORD`
from `.env` (`setup.sh` creates this login). It manages users, rooms, members and server statistics. `ketesa-config.json` locks it
to this server and marks `@rcip-*` users as managed by RCIP, so they aren't edited by accident.
Known issue: the room "Creator" field shows an error for room version 12; the rest of the page works.

## Files

| File | What it is |
|---|---|
| `docker-compose.yml` | Postgres + Synapse + Sygnal push gateway + Ketesa admin UI. Postgres and Sygnal are not exposed to the host. |
| `sygnal-data/` | Sygnal's config and VAPID private key (Web Push). Not for git; `setup-push.sh` creates it. |
| `setup-push.sh` | One-time: creates `sygnal-data/`, lets Synapse call Sygnal, prints the VAPID public key for rcip-ux. |
| `.env` | Postgres password and the local admin login (`admin-local`). Not for git; `setup-config.sh` creates it (`.env.example` explains each value). |
| `synapse-data/homeserver.yaml` | Synapse config: Postgres, no federation, no sign-up, RCIP app service and policy module, names fixed by RCIP, no Synapse file storage. |
| `synapse-data/rcip-appservice.yaml` | RCIP's backend identity. Its `as_token` goes in rcip-api's `RCIP_MATRIX_AS_TOKEN`; it acts as the admin `@rcip-system` and owns every `#rcip-*` room alias. RCIP users are ordinary users (Synapse counts no unread messages for app service users). |
| `synapse-modules/rcip_policy.py` | Only RCIP's system user may create rooms, invite people or claim aliases. |
| `ketesa-config.json` | Admin UI settings. |
| `setup.sh` | One command for the whole setup (runs the scripts below in order). |
| `setup-config.sh` | One-time: creates `.env` and `synapse-data/` with fresh secrets for this environment. |
| `setup-system-user.sh` | One-time system user setup. |
| `smoke-test.sh` | Runs RCIP's chat steps against Synapse with raw API calls and checks each result, unread counts included. |

## Not set up yet

- Push notifications on a real iPhone (untested). Push works in desktop browsers (Sygnal with Web
  Push, no Firebase); see "Push notifications" in [INTEGRATION.md](INTEGRATION.md).
- HTTPS, a real domain, backups, and production sizing.

## Stop / reset

```bash
docker compose down
```

Delete everything, including messages:

```bash
docker compose down -v
```
