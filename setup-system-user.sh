#!/usr/bin/env bash
# One-time setup after the first `docker compose up -d`: creates RCIP's system user
# (@rcip-system) and makes it a Synapse admin, which rcip-api needs to issue user tokens,
# set names and deactivate users. Safe to run again.
set -euo pipefail
cd "$(dirname "$0")"

HS=http://127.0.0.1:8008
AS_TOKEN=$(sed -n 's/^as_token: "\(.*\)"/\1/p' synapse-data/rcip-appservice.yaml)
SERVER=$(sed -n 's/^server_name: "\(.*\)"/\1/p' synapse-data/homeserver.yaml)

curl -s -X POST "$HS/_matrix/client/v3/register" -H "Authorization: Bearer $AS_TOKEN" -H 'Content-Type: application/json' \
  -d '{"type":"m.login.application_service","username":"rcip-system","inhibit_login":true}' >/dev/null
docker compose exec -T postgres psql -q -U synapse -d synapse \
  -c "UPDATE users SET admin = 1 WHERE name = '@rcip-system:$SERVER';"
# Synapse caches who is an admin.
docker compose restart synapse >/dev/null
for _ in $(seq 1 30); do curl -sf -o /dev/null "$HS/health" && break; sleep 2; done
echo "@rcip-system:$SERVER is ready"
