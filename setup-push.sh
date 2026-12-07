#!/usr/bin/env bash
# Sets up push notifications: Sygnal's config and VAPID key in sygnal-data/, and lets Synapse call Sygnal.
# Run after setup-config.sh (setup.sh runs both). Safe to run again: keeps what already exists.
# Prints the VAPID public key rcip-ux needs.
set -euo pipefail
cd "$(dirname "$0")"

[ -e synapse-data/homeserver.yaml ] || { echo "Run setup-config.sh first." >&2; exit 1; }
SERVER=$(sed -n 's/^server_name: "\(.*\)"/\1/p' synapse-data/homeserver.yaml)
CONTACT=$(sed -n 's/^PUSH_CONTACT_EMAIL=//p' .env 2>/dev/null)
CONTACT=${CONTACT:-push@$SERVER}

umask 077
mkdir -p sygnal-data
if [ ! -f sygnal-data/vapid_private.pem ]; then
  openssl ecparam -name prime256v1 -genkey -noout -out sygnal-data/vapid_private.pem
  echo "Created VAPID key (sygnal-data/vapid_private.pem). Keep it: a new key cancels every browser's subscription."
fi
if [ ! -f sygnal-data/sygnal.yaml ]; then
  cat > sygnal-data/sygnal.yaml <<YML
# Written by setup-push.sh. Sygnal delivers Synapse's notifications to browsers with Web Push.
http:
  bind_addresses: ['0.0.0.0']
  port: 5000
log:
  setup:   # Python logging dictConfig; Sygnal starts only with one
    version: 1
    disable_existing_loggers: false
    formatters:
      normal: {format: "%(asctime)s %(levelname)s %(name)s %(message)s"}
    handlers:
      stderr: {class: logging.StreamHandler, formatter: normal, stream: "ext://sys.stderr"}
    root: {handlers: [stderr], level: INFO}
apps:
  # rcip-ux registers its pusher with this app_id.
  com.rcip.web:
    type: webpush
    vapid_private_key: /data/vapid_private.pem
    vapid_contact_email: $CONTACT    # push services contact this address about problems
    # Only real browser push services, so a pusher can't make Sygnal call anything else.
    allowed_endpoints:
      - fcm.googleapis.com              # Chrome, Android
      - "*.push.services.mozilla.com"   # Firefox
      - "*.push.apple.com"              # Safari, iOS
      - "*.notify.windows.com"          # Edge
YML
  echo "Created sygnal-data/sygnal.yaml (contact: $CONTACT)"
fi

# Synapse refuses to call private IPs; allow Sygnal's fixed IP from docker-compose.yml, nothing else.
if ! grep -q '^ip_range_whitelist:' synapse-data/homeserver.yaml; then
  IMAGE=$(sed -n 's|^ *image: *\(matrixdotorg/synapse:.*\)|\1|p' docker-compose.yml)
  docker run --rm -v "$PWD/synapse-data:/data" --entrypoint sh "$IMAGE" -c \
    'printf "# Push gateway (Sygnal) on the compose push network\nip_range_whitelist:\n  - 172.31.254.2/32\n" >> /data/homeserver.yaml'
  echo "Allowed Synapse to call Sygnal (ip_range_whitelist)"
  if [ -n "$(docker compose ps -q synapse 2>/dev/null)" ]; then docker compose restart synapse; fi
fi

echo "VAPID public key for rcip-ux (not secret):"
echo "  $(openssl ec -in sygnal-data/vapid_private.pem -pubout -outform DER 2>/dev/null | tail -c 65 | base64 | tr '/+' '_-' | tr -d '=\n')"
