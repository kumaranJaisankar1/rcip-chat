#!/usr/bin/env bash
# Creates this environment's secrets and Synapse config: .env and synapse-data/ (DEPLOYMENT.md steps 2-5).
# Run once per environment, before the first `docker compose up -d`. Never overwrites an existing config.
#
#   Local:     ./setup-config.sh
#   SIT/prod:  ./setup-config.sh <server-name> <public-url>
#              e.g. ./setup-config.sh chat-sit.rcip.internal https://chat-sit.example.com
#
# External database: put POSTGRES_HOST (and optionally POSTGRES_PORT, POSTGRES_DB, POSTGRES_USER)
# with POSTGRES_PASSWORD in .env before running. Synapse then uses that server instead of the bundled
# Postgres container, and docker-compose.override.yml is written to stop starting it. See .env.example.
#
# The server name is permanent: it is part of every user id and room alias (see DEPLOYMENT.md).
# At the end it prints the RCIP_MATRIX_* values rcip-api needs.
set -euo pipefail
cd "$(dirname "$0")"

SERVER=${1:-chat.rcip.local}
PUBLIC_URL=${2:-}
IMAGE=$(sed -n 's|^ *image: *\(matrixdotorg/synapse:.*\)|\1|p' docker-compose.yml)

if [ -e synapse-data/homeserver.yaml ]; then
  echo "synapse-data/homeserver.yaml already exists; nothing changed. Delete synapse-data/ first to start over." >&2
  exit 1
fi

umask 077
if [ ! -f .env ]; then
  printf 'POSTGRES_PASSWORD=%s\nSYNAPSE_ADMIN_USER=admin-local\nSYNAPSE_ADMIN_PASSWORD=%s\n' \
    "$(openssl rand -hex 24)" "$(openssl rand -hex 16)" > .env
  echo "Created .env with new random passwords"
fi
PG_PASSWORD=$(sed -n 's/^POSTGRES_PASSWORD=//p' .env)
if [ -z "$PG_PASSWORD" ] || [ "$PG_PASSWORD" = change-me ]; then
  echo "Set a real POSTGRES_PASSWORD in .env (openssl rand -hex 24), or delete .env to generate one." >&2
  exit 1
fi
env_val() { sed -n "s/^$1=//p" .env; }
PG_HOST=$(env_val POSTGRES_HOST)

# Built in synapse-data.new and moved into place only when complete, so a failure leaves nothing half done.
NEW=synapse-data.new
rm -rf "$NEW"; mkdir "$NEW"
trap 'rm -rf "$NEW"' EXIT

# Step 3: Synapse writes homeserver.yaml, the signing key and its own internal secrets.
docker run --rm -v "$PWD/$NEW:/data" -e SYNAPSE_SERVER_NAME="$SERVER" -e SYNAPSE_REPORT_STATS=no \
  "$IMAGE" generate >/dev/null

# Steps 4-5, inside the Synapse image (files there belong to Synapse's user, and it has Python).
docker run --rm -i -v "$PWD/$NEW:/data" --entrypoint python3 \
  -e SERVER="$SERVER" -e PUBLIC_URL="$PUBLIC_URL" -e PG_PASSWORD="$PG_PASSWORD" \
  -e PG_HOST="$PG_HOST" -e PG_PORT="$(env_val POSTGRES_PORT)" \
  -e PG_DB="$(env_val POSTGRES_DB)" -e PG_USER="$(env_val POSTGRES_USER)" \
  -e AS_TOKEN="$(openssl rand -hex 32)" -e HS_TOKEN="$(openssl rand -hex 32)" \
  "$IMAGE" - <<'PY'
import json, os, re
e = os.environ
path = "/data/homeserver.yaml"
hs = open(path).read()

def swap(old, new):
    global hs
    if old not in hs:
        raise SystemExit(f"setup-config.sh: Synapse's generated config changed; can't find: {old!r}")
    hs = hs.replace(old, new, 1)

hs, n = re.subn(r"\n *- federation\n", "\n", hs, count=1)
if not n:
    raise SystemExit("setup-config.sh: Synapse's generated config changed; can't find the federation listener")
q = json.dumps  # a JSON string is a valid YAML string, whatever characters the password has
swap("  name: sqlite3\n  args:\n    database: /data/homeserver.db\n",
     "  name: psycopg2\n  args:\n"
     f"    user: {q(e['PG_USER'] or 'synapse')}\n"
     f"    password: {q(e['PG_PASSWORD'])}\n"
     f"    dbname: {q(e['PG_DB'] or 'synapse')}\n"
     f"    host: {q(e['PG_HOST'] or 'postgres')}\n"
     f"    port: {int(e['PG_PORT'] or 5432)}\n"
     "    cp_min: 5\n    cp_max: 10\n")
swap('trusted_key_servers:\n  - server_name: "matrix.org"', "trusted_key_servers: []")

hs = hs.rstrip("\n") + "\n"
if e["PUBLIC_URL"]:
    hs += f'public_baseurl: "{e["PUBLIC_URL"].rstrip("/")}/"\n'
hs += f"""# ---- RCIP: private chat server, not part of the public Matrix network ----
federation_domain_whitelist: []
enable_registration: false
app_service_config_files:
  - /data/rcip-appservice.yaml
max_upload_size: 20M

# Users can't start rooms or invite: RCIP's backend decides who talks to whom.
modules:
  - module: rcip_policy.RcipPolicy
    config:
      system_user: "@rcip-system:{e['SERVER']}"
# Names come from RCIP; users can't rename themselves.
enable_set_displayname: false
enable_set_avatar_url: false
require_auth_for_profile_requests: true
limit_profile_requests_to_users_who_share_rooms: true
# Attachments live in RCIP's S3 bucket with membership checks, so Synapse stores no files.
enable_media_repo: false
"""
open(path, "w").write(hs)

alias = re.escape(e["SERVER"]).replace("\\", "\\\\")  # escaped once more for the YAML string
open("/data/rcip-appservice.yaml", "w").write(f"""# RCIP's backend acts through this application service (replaces Stream's server key/secret).
# It acts as the system user @rcip-system (a Synapse admin) and owns #rcip-* room aliases.
id: rcip
url: null                     # RCIP only calls Synapse; Synapse never pushes events to RCIP (yet)
as_token: "{e['AS_TOKEN']}"
hs_token: "{e['HS_TOKEN']}"
sender_localpart: rcip-system
rate_limited: false
namespaces:
  # No user namespace: RCIP users are ordinary Synapse users, managed with the admin API.
  # Synapse doesn't count unread messages (or send push) for users an app service owns.
  users: []
  aliases:
    - exclusive: true
      regex: "#rcip-.*:{alias}"
  rooms: []
""")
os.chmod("/data/rcip-appservice.yaml", 0o600)
for root, dirs, files in os.walk("/data"):
    for n in dirs + files:
        os.chown(os.path.join(root, n), 991, 991)  # Synapse's user in the image
PY
rmdir synapse-data 2>/dev/null || true   # a fresh clone may have an empty one
mv "$NEW" synapse-data

if [ -n "$PG_HOST" ]; then
  # The bundled Postgres goes into a profile nobody enables, so plain `docker compose up` skips it.
  cat > docker-compose.override.yml <<'YML'
# Written by setup-config.sh: Synapse uses the external database in .env (POSTGRES_HOST).
services:
  postgres:
    profiles: [bundled-db]
  synapse:
    depends_on: !reset {}
YML
  echo "External database $PG_HOST: bundled Postgres disabled (docker-compose.override.yml)"
fi

AS_TOKEN=$(sed -n 's/^as_token: "\(.*\)"/\1/p' synapse-data/rcip-appservice.yaml)
cat <<EOF

Config created for server name: $SERVER
Next:  docker compose up -d  &&  ./setup-system-user.sh  &&  ./smoke-test.sh

Give rcip-api these values (local: rcip-api/.env; SIT/prod: your secrets manager). Keep the token secret.
RCIP_MATRIX_URL is how rcip-api reaches Synapse: change it to Synapse's private address if rcip-api runs on another host.
  RCIP_MATRIX_URL=http://localhost:8008
  RCIP_MATRIX_SERVER_NAME=$SERVER
  RCIP_MATRIX_AS_TOKEN=$AS_TOKEN
EOF
[ -n "$PUBLIC_URL" ] && echo "  RCIP_MATRIX_PUBLIC_URL=$PUBLIC_URL"
exit 0
