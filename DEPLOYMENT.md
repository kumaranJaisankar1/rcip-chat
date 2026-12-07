# Deploying the RCIP chat server

How to run the Matrix (Synapse) chat server for an RCIP environment (SIT, production), and connect
rcip-api to it. For local development, see [README.md](README.md). For how rcip-api and rcip-ux
use the server, see [INTEGRATION.md](INTEGRATION.md).

## What gets deployed

| Container | Image | Purpose | Exposed |
|---|---|---|---|
| `postgres` | `postgres:16.11-alpine` | Synapse's database: messages, rooms, users | Never |
| `synapse` | `matrixdotorg/synapse:v1.166.0` | The chat server | `127.0.0.1:8008`, then your reverse proxy |
| `ketesa` | `ghcr.io/etkecc/ketesa:v1.5.2` | Admin web UI (optional) | `127.0.0.1:8080` only; reach it over an SSH tunnel |
| `sygnal` | `matrixdotorg/sygnal:v0.17.0` | Push gateway: delivers notifications to browsers with Web Push | Never; only Synapse calls it, on the compose network |

Attachments are **not** stored here. They stay in RCIP's S3 bucket, handled by rcip-api.

```
Browser ──HTTPS──> reverse proxy ──> Synapse :8008   (only /_matrix/client/* and /health)
rcip-api ─────────── private network ──> Synapse :8008   (client + admin API)
```

The admin API (`/_synapse/admin/*`) must never be reachable from the internet. rcip-api calls it
over the private network, with the app service token.

## Before you start

- **A Linux host with Docker and Docker Compose.** 2 vCPU and 4 GB RAM is enough for a few
  thousand users (estimate). It can be the rcip-api host or a separate one.
- **A public HTTPS address for browsers**, for example `chat.rcip.example.com`, on your existing
  reverse proxy with a TLS certificate.
- **Private network access from rcip-api to port 8008** on this host. If they're on different
  hosts, allow only the rcip-api host in the security group or firewall.
- **A server name for each environment.** See the warning below.
- **Outbound HTTPS (443) from this host to the browser push services**, for push notifications:
  `fcm.googleapis.com` (Chrome), `*.push.services.mozilla.com` (Firefox), `*.push.apple.com`
  (Safari, iOS), `*.notify.windows.com` (Edge). Without it notifications silently don't arrive.
- **Docker network `172.31.254.0/29` free.** Sygnal gets a fixed IP there so Synapse can be allowed
  to call it and nothing else private. If it clashes, change it in `docker-compose.yml` and in
  `ip_range_whitelist` in `homeserver.yaml`.

> **The server name is permanent.** It is part of every user id (`@rcip-12:<server name>`) and room
> alias, and Synapse can't change it later. Pick one per environment and never reuse it across
> environments. Federation is off, so it doesn't need to resolve in DNS. Using the public host
> name is the simplest choice, for example `chat.rcip.example.com` (production) and
> `chat-sit.rcip.example.com` (SIT).

### Server name vs. addresses

These are easy to mix up. The server name is a **label**; the two URLs are **addresses**.

| Setting | What it is | Who uses it | Example (production) |
|---|---|---|---|
| Server name (`RCIP_MATRIX_SERVER_NAME`) | Permanent label inside every id: `@rcip-42:chat.rcip.example.com`, `#rcip-project-7:chat.rcip.example.com`. Nothing connects to it. | Synapse, rcip-api | `chat.rcip.example.com` |
| Internal URL (`RCIP_MATRIX_URL`) | Where **rcip-api** reaches Synapse, over the private network. Includes the admin API, so never public. | rcip-api | `http://10.0.1.20:8008`, or `http://127.0.0.1:8008` when rcip-api runs on the same host |
| Public URL (`RCIP_MATRIX_PUBLIC_URL`) | Where **browsers** reach Synapse, through the HTTPS reverse proxy. rcip-api hands it to rcip-ux with each chat token. | rcip-ux (browser) | `https://chat.rcip.example.com` |

The server name and the public host name may be the same text, as in this example, but they do
different jobs: you can later move Synapse to another host or URL, but never change its server name.

`setup.sh` prints `RCIP_MATRIX_URL=http://localhost:8008` because that is how Synapse is reached on
the machine it runs on. If rcip-api runs on another host, replace it with Synapse's private address.

Example values per environment:

| Environment | Server name | `RCIP_MATRIX_URL` (rcip-api) | `RCIP_MATRIX_PUBLIC_URL` (browser) |
|---|---|---|---|
| Local (developer Mac) | `chat.rcip.local` | `http://localhost:8008` | not needed (same as `RCIP_MATRIX_URL`) |
| SIT | `chat-sit.rcip.example.com` | `http://10.0.2.15:8008` | `https://chat-sit.rcip.example.com` |
| Production | `chat.rcip.example.com` | `http://10.0.1.20:8008` | `https://chat.rcip.example.com` |

Each environment has its own server name and its own token; never copy either between them.

In the commands below, replace:

| Placeholder | Example |
|---|---|
| `SERVER_NAME` | `chat.rcip.example.com` |
| `PUBLIC_URL` | `https://chat.rcip.example.com` |
| `SERVER_NAME_REGEX` | `chat\\.rcip\\.example\\.com` (dots escaped, double backslash in YAML) |

## 1. Copy the server files

Copy this folder to the host, for example `/opt/rcip-chat`, **without** `.env`, `synapse-data/` and `sygnal-data/`.
Those hold one environment's secrets, so every environment gets its own.

```bash
cd /opt/rcip-chat
```

## 2. Create `.env` and the Synapse config (one command)

```bash
git clone https://github.com/kumaranJaisankar1/rcip-chat.git /opt/rcip-chat   # if not copied in step 1
cd /opt/rcip-chat
sudo ./setup.sh SERVER_NAME PUBLIC_URL
# e.g. sudo ./setup.sh chat-sit.rcip.internal https://chat-sit.example.com
```

`setup.sh` runs `setup-config.sh` (below) and `setup-push.sh` (push notifications: Sygnal's config, a new VAPID key, and the VAPID public key printed for rcip-ux), then step 6 (start, system user, smoke test) and creates
the Ketesa admin login from `.env`. Running only `sudo ./setup-config.sh SERVER_NAME PUBLIC_URL`
creates the config without starting anything.

It does steps 3 to 5 below for you:

- creates `.env` with a random Postgres password (and a Ketesa admin password), unless `.env` exists;
- generates `synapse-data/` with Synapse's own fresh secrets and signing key;
- applies the RCIP settings to `homeserver.yaml` and writes `rcip-appservice.yaml` with two new tokens;
- prints the `RCIP_MATRIX_*` values for rcip-api, including the `as_token`. **Put that token straight
  into your secrets manager** (step 8). You can read it again later from `synapse-data/rcip-appservice.yaml`.

It refuses to run if `synapse-data/homeserver.yaml` already exists, so it can't overwrite a live
server's keys. On Linux the files belong to Synapse's user (uid 991), so use `sudo` for this script,
`setup-system-user.sh` and `smoke-test.sh`. Then go to step 6.

**Using an existing Postgres server** instead of the bundled container: create a database and user
for Synapse there first (its own database, never the rcip one; Synapse requires `C` collation):

```sql
CREATE USER synapse WITH PASSWORD '<strong-password>';
CREATE DATABASE synapse ENCODING 'UTF8' LC_COLLATE='C' LC_CTYPE='C' TEMPLATE template0 OWNER synapse;
```

Then, before running `setup.sh`, create `.env` from `.env.example` and set `POSTGRES_HOST` (and
`POSTGRES_PORT`, `POSTGRES_DB`, `POSTGRES_USER` if not `5432`/`synapse`/`synapse`), with that user's
password as `POSTGRES_PASSWORD`. The host must be reachable from this server (allow it in the
database's security group) and resolve inside the container, so use an IP or RDS endpoint. The
script writes it into `homeserver.yaml` and creates `docker-compose.override.yml`, which stops the
bundled Postgres from starting.

Steps 3 to 5 describe what the script does, for reference or for doing it by hand.

## 3. Generate the Synapse config

```bash
docker run --rm -v "$PWD/synapse-data:/data" \
  -e SYNAPSE_SERVER_NAME=SERVER_NAME -e SYNAPSE_REPORT_STATS=no \
  matrixdotorg/synapse:v1.166.0 generate
```

This creates `synapse-data/homeserver.yaml`, the signing key and the log config, with fresh
secrets (`registration_shared_secret`, `macaroon_secret_key`, `form_secret`).

## 4. Edit `synapse-data/homeserver.yaml`

**a. Database:** replace the `database:` block (it defaults to SQLite) with Postgres. Use the
password from `.env`:

```yaml
database:
  name: psycopg2
  args:
    user: synapse
    password: "<POSTGRES_PASSWORD from .env>"
    dbname: synapse
    host: postgres
    cp_min: 5
    cp_max: 10
```

**b. Listener:** in `listeners`, remove `federation` from `names`, leaving only `client`. Keep
`x_forwarded: true` so Synapse logs the real client address from your proxy.

**c. Key servers:** replace the `trusted_key_servers` block with:

```yaml
trusted_key_servers: []
```

**d. Append the RCIP settings** at the end of the file:

```yaml
public_baseurl: "PUBLIC_URL/"

# ---- RCIP: private chat server, not part of the public Matrix network ----
federation_domain_whitelist: []
enable_registration: false
app_service_config_files:
  - /data/rcip-appservice.yaml
max_upload_size: 20M

# Users can't start rooms or invite: RCIP's backend decides who talks to whom.
modules:
  - module: rcip_policy.RcipPolicy
    config:
      system_user: "@rcip-system:SERVER_NAME"
# Names come from RCIP; users can't rename themselves.
enable_set_displayname: false
enable_set_avatar_url: false
require_auth_for_profile_requests: true
limit_profile_requests_to_users_who_share_rooms: true
# Attachments live in RCIP's S3 bucket with membership checks, so Synapse stores no files.
enable_media_repo: false
```

## 5. Create `synapse-data/rcip-appservice.yaml`

This is rcip-api's identity on the chat server. Generate fresh tokens for every environment:

```bash
AS=$(openssl rand -hex 32); HS=$(openssl rand -hex 32)
cat > synapse-data/rcip-appservice.yaml <<EOF
# RCIP's backend. It acts as the system user @rcip-system (a Synapse admin) and owns #rcip-* aliases.
id: rcip
url: null
as_token: "$AS"
hs_token: "$HS"
sender_localpart: rcip-system
rate_limited: false
namespaces:
  # Keep this empty. Synapse counts no unread messages (and sends no push) for users an app service owns.
  users: []
  aliases:
    - exclusive: true
      regex: "#rcip-.*:SERVER_NAME_REGEX"
  rooms: []
EOF
chmod 600 synapse-data/rcip-appservice.yaml
echo "RCIP_MATRIX_AS_TOKEN for rcip-api: $AS"
```

Store the `as_token` in your secrets manager. rcip-api needs it in step 8.

> **Don't add a `users` namespace.** RCIP users must be ordinary Synapse users. With a users
> namespace, unread badges stay at 0. This happened during development.

## 6. Start and set up

```bash
docker compose up -d
docker compose ps          # postgres and synapse should be "healthy"
./setup-system-user.sh     # once per environment: creates @rcip-system and makes it a Synapse admin
./smoke-test.sh            # 20 checks; must end with "All checks passed"
```

`setup-system-user.sh` restarts Synapse, because Synapse caches who is an admin. `smoke-test.sh`
creates a few `@rcip-<timestamp>` test users and one test room. They're harmless; delete them in
Ketesa if you prefer.

## 7. Reverse proxy

Browsers need `/_matrix/client/*` (and `/health` for monitoring). Nothing else. Example for nginx:

```nginx
server {
    listen 443 ssl http2;
    server_name chat.rcip.example.com;
    # ssl_certificate / ssl_certificate_key: as on your other RCIP sites

    location /_matrix/client/ {
        proxy_pass http://127.0.0.1:8008;
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $remote_addr;
        proxy_set_header X-Forwarded-Proto $scheme;
        proxy_read_timeout 90s;   # sync requests wait up to 30 s for new messages
    }
    location = /health { proxy_pass http://127.0.0.1:8008; }

    # Admin API, federation and everything else stay private.
    location / { return 404; }
}
```

- Synapse sends its own CORS headers; don't add or strip them in the proxy.
- No WebSocket setup is needed: Matrix clients use long-polling HTTP.
- If nginx runs on a different host from Synapse, change `127.0.0.1:8008` to the Synapse host's
  private address, and open port 8008 to the proxy host only.

Check from outside:

```bash
curl -s https://chat.rcip.example.com/_matrix/client/versions | head -c 80; echo
curl -s -o /dev/null -w '%{http_code}\n' https://chat.rcip.example.com/_synapse/admin/v1/server_version   # must be 404
```

## 8. Connect rcip-api

Set these environment variables for rcip-api and restart it (see "Server name vs. addresses" above):

| Variable | Value |
|---|---|
| `RCIP_MATRIX_URL` | How rcip-api reaches Synapse privately, e.g. `http://10.0.1.20:8008` (or `http://127.0.0.1:8008` on the same host) |
| `RCIP_MATRIX_PUBLIC_URL` | `PUBLIC_URL`, the address browsers use |
| `RCIP_MATRIX_SERVER_NAME` | `SERVER_NAME`, exactly as given to `setup.sh` |
| `RCIP_MATRIX_AS_TOKEN` | The `as_token` that `setup.sh` printed (step 2), also in `synapse-data/rcip-appservice.yaml` (secret) |

Example for production, with Synapse on its own host at `10.0.1.20`:

```bash
sudo ./setup.sh chat.rcip.example.com https://chat.rcip.example.com   # on the chat host
```

```
# rcip-api (from your secrets manager, not a file in git)
RCIP_MATRIX_URL=http://10.0.1.20:8008
RCIP_MATRIX_PUBLIC_URL=https://chat.rcip.example.com
RCIP_MATRIX_SERVER_NAME=chat.rcip.example.com
RCIP_MATRIX_AS_TOKEN=<as_token printed by setup.sh>
```

If any of the URL, server name or token is blank, chat is switched off: `/api/v1/chat/token`
returns 503 and the rest of RCIP works normally.

Then, **once per environment**, create every project and CA firm chat. Call this as a platform
admin, for example from Swagger UI or with the admin's session:

```
POST /api/v1/chat/admin/backfill      → {"queued": <number of chats>}
```

The work runs in the background; watch rcip-api's log for `[chat-sync]` warnings.

rcip-ux needs no configuration. It gets the chat server address and a token from rcip-api.

## 9. Admin UI (Ketesa), optional

Ketesa is bound to `127.0.0.1:8080`. Use an SSH tunnel from your machine:

```bash
ssh -L 8080:127.0.0.1:8080 -L 8008:127.0.0.1:8008 user@chat-host
```

Then open http://localhost:8080. To sign in you need a human admin account; create one on the host:

```bash
docker compose exec synapse register_new_matrix_user -c /data/homeserver.yaml --admin -u <name> http://localhost:8008
```

`ketesa-config.json` limits Ketesa to `http://localhost:8008` and marks `@rcip-*` users as managed
by RCIP. If you use a different address, change `restrictBaseUrl`. Leave Ketesa out of production
entirely if no one needs it: remove the `ketesa` service from `docker-compose.yml`.

## 10. Operations

**Backups** (do both, daily, and keep copies off the host):

```bash
docker compose exec -T postgres pg_dump -U synapse -Fc synapse > "synapse-$(date +%F).dump"
tar czf "synapse-data-$(date +%F).tgz" synapse-data sygnal-data   # config, signing key, app service tokens, VAPID key
```

Losing `sygnal-data/vapid_private.pem` cancels every browser's push subscription; users must turn
notifications on again.

Restore into a fresh Postgres with `pg_restore -U synapse -d synapse --clean`. Losing the signing
key or `synapse-data/` means regenerating secrets and re-pointing rcip-api.

**Upgrading Synapse:**
1. Read the release notes for every version between yours and the new one ("Upgrading" section).
2. Back up (above).
3. Change the image tag in `docker-compose.yml`, then:
   ```bash
   docker compose pull synapse && docker compose up -d synapse && ./smoke-test.sh
   ```
4. Database migrations run on start. Don't skip several major releases at once.

**Monitoring:** `GET /health` returns `OK`. Watch disk space for Postgres, and the Synapse log:

```bash
docker compose logs -f --tail 100 synapse
```

**Rotating the app service token:** generate a new `as_token` in `rcip-appservice.yaml`, restart
Synapse (`docker compose restart synapse`), update `RCIP_MATRIX_AS_TOKEN` and restart rcip-api.
Chat is unavailable between the two restarts.

## Troubleshooting

| Symptom | Likely cause | Fix |
|---|---|---|
| "Chat is connecting or not available" in RCIP; `/api/v1/chat/token` returns 503 | rcip-api has no Matrix settings | Set the `RCIP_MATRIX_*` variables and restart rcip-api |
| Token endpoint returns 500, log shows `M_FORBIDDEN: You are not a server admin` | `@rcip-system` isn't an admin, or Synapse wasn't restarted | Run `./setup-system-user.sh` |
| `M_UNKNOWN_TOKEN` from rcip-api | `RCIP_MATRIX_AS_TOKEN` doesn't match `as_token` | Copy the token again; restart rcip-api |
| Browser can't connect; network errors to the chat address | `RCIP_MATRIX_PUBLIC_URL` wrong, or the proxy doesn't forward `/_matrix/client/` | Check step 7's `curl` |
| Unread badges always 0 | A `users` namespace in `rcip-appservice.yaml` | Make it `users: []`, restart Synapse |
| Synapse won't start: "database ... collation" | Postgres created without C collation | Keep `POSTGRES_INITDB_ARGS` from `docker-compose.yml`; recreate the empty database |
| Synapse won't start: `rcip_policy` import error | The `synapse-modules` mount or `PYTHONPATH` is missing | Use the `synapse` service exactly as in `docker-compose.yml` |
| A user is missing from a project chat | A membership change RCIP had no hook for | Run the backfill (step 8), or wait: users are re-synced when they next open chat |

## Checklist for a new environment

- [ ] Server name chosen (permanent) and public HTTPS address ready
- [ ] `.env`, `synapse-data/` and `sygnal-data/` created on the host, not copied from another environment
- [ ] Outbound 443 to the browser push services allowed; VAPID public key given to rcip-ux
- [ ] `sudo ./setup.sh SERVER_NAME PUBLIC_URL` run and passed (step 2), `as_token` stored in the secrets manager
- [ ] `docker compose up -d`, `./setup-system-user.sh`, `./smoke-test.sh` all pass
- [ ] Proxy serves `/_matrix/client/` and returns 404 for `/_synapse/admin/`
- [ ] Port 8008 reachable from rcip-api only
- [ ] rcip-api `RCIP_MATRIX_*` set, restarted, backfill run
- [ ] Backups scheduled and one restore tested
- [ ] Signed in to RCIP as two users and exchanged a message (unread badge, file, reply)
