#!/usr/bin/env bash
# Sets up the whole chat server in one go: config and secrets, start, RCIP system user,
# Ketesa admin login, smoke test. Safe to run again: steps already done are kept.
#
#   Local:     ./setup.sh
#   SIT/prod:  sudo ./setup.sh <server-name> <public-url>
#   External Postgres: set POSTGRES_HOST etc. in .env first (see .env.example).
set -euo pipefail
cd "$(dirname "$0")"

if [ -e synapse-data/homeserver.yaml ]; then
  echo "== Config exists, keeping it"
else
  echo "== Creating config"
  ./setup-config.sh "$@"
fi

echo "== Push notifications"
./setup-push.sh

echo "== Starting server"
docker compose up -d --wait

echo "== RCIP system user"
./setup-system-user.sh

echo "== Ketesa admin login"
ADMIN_USER=$(sed -n 's/^SYNAPSE_ADMIN_USER=//p' .env)
ADMIN_PASSWORD=$(sed -n 's/^SYNAPSE_ADMIN_PASSWORD=//p' .env)
if [ -n "$ADMIN_USER" ] && [ -n "$ADMIN_PASSWORD" ] && [ "$ADMIN_PASSWORD" != change-me ]; then
  if out=$(docker compose exec -T synapse register_new_matrix_user -c /data/homeserver.yaml --admin \
      -u "$ADMIN_USER" -p "$ADMIN_PASSWORD" http://localhost:8008 2>&1); then
    echo "Created $ADMIN_USER (password in .env)"
  elif grep -q 'already taken' <<<"$out"; then
    echo "$ADMIN_USER already exists"
  else
    echo "$out" >&2; exit 1
  fi
else
  echo "Skipped: set SYNAPSE_ADMIN_USER and SYNAPSE_ADMIN_PASSWORD in .env to create it"
fi

echo "== Smoke test"
./smoke-test.sh

SERVER=$(sed -n 's/^server_name: "\(.*\)"/\1/p' synapse-data/homeserver.yaml)
AS_TOKEN=$(sed -n 's/^as_token: "\(.*\)"/\1/p' synapse-data/rcip-appservice.yaml)
cat <<EOF

Chat server ready: http://127.0.0.1:8008   Admin UI: http://localhost:8080
rcip-api settings (local: rcip-api/.env; SIT/prod: your secrets manager). Keep the token secret.
RCIP_MATRIX_URL is how rcip-api reaches Synapse: change it to Synapse's private address if rcip-api runs on another host.
  RCIP_MATRIX_URL=http://localhost:8008
  RCIP_MATRIX_SERVER_NAME=$SERVER
  RCIP_MATRIX_AS_TOKEN=$AS_TOKEN
EOF
PUBLIC_URL=$(sed -n 's/^public_baseurl: "\(.*\)\/"/\1/p' synapse-data/homeserver.yaml)
[ -n "$PUBLIC_URL" ] && echo "  RCIP_MATRIX_PUBLIC_URL=$PUBLIC_URL"
exit 0
