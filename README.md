# Local Matrix chat server for RCIP

A private Matrix server (Synapse v1.166.0 + Postgres 16) that RCIP chat runs on, replacing Stream.
Federation is off: it does not talk to the public Matrix network.
Design and reasons: `rcip-ux/docs/adr/0002-chat-on-self-hosted-matrix.md`.

- [DEPLOYMENT.md](DEPLOYMENT.md): setting up SIT or production, reverse proxy, backups, upgrades.
- [INTEGRATION.md](INTEGRATION.md): how rcip-api and rcip-ux use the chat server, how to extend it,
  and how to use the same server for another application.

## Run

First time only: create `.env` and `synapse-data/` (secrets, so not in git). It prints the
`RCIP_MATRIX_*` values for rcip-api's `.env`:

```bash
./setup-config.sh
```

Start the server:

```bash
docker compose up -d
```

First time only (creates RCIP's system user and makes it a Synapse admin; safe to repeat):

```bash
./setup-system-user.sh
```

Check the server does what RCIP needs:

```bash
./smoke-test.sh
```

Server: http://127.0.0.1:8008 · server name `chat.rcip.local`

## Connect RCIP

`rcip-api/.env`:

```
RCIP_MATRIX_URL=http://localhost:8008
RCIP_MATRIX_SERVER_NAME=chat.rcip.local
RCIP_MATRIX_AS_TOKEN=<as_token from synapse-data/rcip-appservice.yaml>
```

`RCIP_MATRIX_PUBLIC_URL` is the address browsers use, when it differs from how rcip-api reaches Synapse.
rcip-ux needs no settings: it gets the address and a token from `GET /api/v1/chat/token`.

Test rcip-api's chat against this server:

```bash
cd ../rcip_project/rcip-api && export $(grep -E '^RCIP_MATRIX_' .env | xargs) && RCIP_MATRIX_IT=true ./mvnw test -Dtest=ChatMatrixIT
```

## Admin UI

Ketesa v1.5.2: http://localhost:8080. Sign in with `SYNAPSE_ADMIN_USER` and `SYNAPSE_ADMIN_PASSWORD`
from `.env`, after creating that login once (it asks for the password):

```bash
docker compose exec synapse register_new_matrix_user -c /data/homeserver.yaml --admin -u admin-local http://localhost:8008
```

It manages users, rooms, members and server statistics. `ketesa-config.json` locks it
to this server and marks `@rcip-*` users as managed by RCIP, so they aren't edited by accident.
Known issue: the room "Creator" field shows an error for room version 12; the rest of the page works.

## Files

| File | What it is |
|---|---|
| `docker-compose.yml` | Postgres + Synapse + Ketesa admin UI. Postgres is not exposed to the host. |
| `.env` | Postgres password and the local admin login (`admin-local`). Not for git; `setup-config.sh` creates it (`.env.example` explains each value). |
| `synapse-data/homeserver.yaml` | Synapse config: Postgres, no federation, no sign-up, RCIP app service and policy module, names fixed by RCIP, no Synapse file storage. |
| `synapse-data/rcip-appservice.yaml` | RCIP's backend identity. Its `as_token` goes in rcip-api's `RCIP_MATRIX_AS_TOKEN`; it acts as the admin `@rcip-system` and owns every `#rcip-*` room alias. RCIP users are ordinary users (Synapse counts no unread messages for app service users). |
| `synapse-modules/rcip_policy.py` | Only RCIP's system user may create rooms, invite people or claim aliases. |
| `ketesa-config.json` | Admin UI settings. |
| `setup-config.sh` | One-time: creates `.env` and `synapse-data/` with fresh secrets for this environment. |
| `setup-system-user.sh` | One-time system user setup. |
| `smoke-test.sh` | Runs RCIP's chat steps against Synapse with raw API calls and checks each result, unread counts included. |

## Not set up yet

- Push notifications (Sygnal push gateway + Firebase/Apple keys).
- HTTPS, a real domain, backups, and production sizing.

## Stop / reset

```bash
docker compose down
```

Delete everything, including messages:

```bash
docker compose down -v
```
