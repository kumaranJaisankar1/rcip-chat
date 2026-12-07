#!/usr/bin/env bash
# Runs the steps rcip-api's ChatSyncService does, against local Synapse, with raw API calls.
# The app service token acts as @rcip-system (a Synapse admin); RCIP users are ordinary users
# managed with the admin API. Exits non-zero on the first wrong result. Needs setup-system-user.sh first.
set -euo pipefail
cd "$(dirname "$0")"

HS=http://127.0.0.1:8008
DOMAIN=$(sed -n 's/^server_name: "\(.*\)"/\1/p' synapse-data/homeserver.yaml)
AS_TOKEN=$(sed -n 's/^as_token: "\(.*\)"/\1/p' synapse-data/rcip-appservice.yaml)
RUN=$(date +%s)   # unique ids so the script can run repeatedly
P="$RUN"          # pretend RCIP user ids: ${P}1 member, ${P}2 member, ${P}3 read-only
OUT=$(mktemp)
trap 'rm -f "$OUT"' EXIT

req() { # req <token> <METHOD> <path> [json]
  curl -s -o "$OUT" -w '%{http_code}' -X "$2" "$HS$3" \
    -H "Authorization: Bearer $1" -H 'Content-Type: application/json' ${4:+-d "$4"}
}
sys() { req "$AS_TOKEN" "$@"; }
expect() { # expect <code> <label> <actual>
  if [ "$3" = "$1" ]; then echo "ok   $2"; else echo "FAIL $2 (got $3, want $1): $(cat "$OUT")"; exit 1; fi
}
uid() { printf '%%40rcip-%s%%3A%s' "$1" "$DOMAIN"; }

# 1. upsertUsers: create RCIP users with their names
for n in 1 2 3; do
  c=$(sys PUT "/_synapse/admin/v2/users/$(uid "$P$n")" "{\"displayname\":\"Smoke $n\"}")
  [ "$c" = 200 ] || [ "$c" = 201 ] && echo "ok   create user rcip-$P$n" || expect 201 "create user rcip-$P$n" "$c"
done

# 2. token(): an hour-long access token per user (what the browser gets)
declare -a TOKEN
for n in 1 2 3; do
  c=$(sys POST "/_synapse/admin/v1/users/$(uid "$P$n")/login" "{\"valid_until_ms\":$(( ($(date +%s)+3600)*1000 ))}")
  expect 200 "issue access token for rcip-$P$n" "$c"
  TOKEN[$n]=$(jq -r .access_token "$OUT")
done

# 3. syncProject: create the project room; rcip-<id>3 is read-only (power 0, sending needs 10)
ROOM_BODY=$(cat <<EOF
{"name":"Project · Smoke $RUN","room_alias_name":"rcip-project-$RUN","preset":"private_chat",
 "power_level_content_override":{"users_default":10,"events_default":10,
   "users":{"@rcip-${P}3:$DOMAIN":0}}}
EOF
)
c=$(sys POST /_matrix/client/v3/createRoom "$ROOM_BODY"); expect 200 "create project room" "$c"
ROOM=$(jq -r .room_id "$OUT"); R=$(jq -rn --arg r "$ROOM" '$r|@uri')

# 4. add members: the admin join API invites as the system user and joins them
for n in 1 2 3; do
  c=$(sys POST "/_synapse/admin/v1/join/$R" "{\"user_id\":\"@rcip-$P$n:$DOMAIN\"}"); expect 200 "add rcip-$P$n" "$c"
done

send() { req "${TOKEN[$1]}" PUT "/_matrix/client/v3/rooms/$R/send/m.room.message/t$RANDOM$RANDOM" '{"msgtype":"m.text","body":"hello"}'; }

# 4b. push: rcip-<id>2 registers a Web Push pusher, as rcip-ux does. The endpoint's host isn't in
# Sygnal's allowed_endpoints, so Sygnal receives the push but sends nothing out.
c=$(req "${TOKEN[2]}" POST /_matrix/client/v3/pushers/set "$(cat <<EOF
{"kind":"http","app_id":"com.rcip.web","pushkey":"smoke-$RUN","app_display_name":"RCIP",
 "device_display_name":"smoke test","lang":"en",
 "data":{"url":"http://sygnal:5000/_matrix/push/v1/notify","endpoint":"https://smoke-$RUN.push.invalid/x","auth":"x"}}
EOF
)")
expect 200 "rcip-${P}2 registers a push subscription" "$c"

# 5. normal member can post, read-only member cannot; the others see it as unread
expect 200 "member rcip-${P}1 sends a message" "$(send 1)"
for _ in 1 2 3 4 5 6 7 8 9 10; do
  docker compose logs --since 2m sygnal 2>/dev/null | grep -q "smoke-$RUN.push.invalid" && break; sleep 1
done
docker compose logs --since 2m sygnal 2>/dev/null | grep -q "smoke-$RUN.push.invalid" \
  && echo "ok   Synapse sent rcip-${P}2's notification to Sygnal" \
  || { echo "FAIL Sygnal got no notification (docker compose logs synapse sygnal)"; exit 1; }
expect 403 "read-only rcip-${P}3 is blocked from sending" "$(send 3)"
sleep 1
req "${TOKEN[2]}" GET "/_matrix/client/v3/sync?timeout=0&full_state=true" >/dev/null
unread=$(jq --arg r "$ROOM" '.rooms.join[$r].unread_notifications.notification_count' "$OUT")
[ "$unread" -ge 1 ] && echo "ok   rcip-${P}2 has $unread unread" || { echo "FAIL rcip-${P}2 has no unread count"; exit 1; }

# 6. remove a member
c=$(sys POST "/_matrix/client/v3/rooms/$R/kick" "{\"user_id\":\"@rcip-${P}2:$DOMAIN\"}"); expect 200 "remove rcip-${P}2" "$c"
expect 403 "removed rcip-${P}2 can no longer send" "$(send 2)"

# 7. freeze the room — only power 100 may post
sys GET "/_matrix/client/v3/rooms/$R/state/m.room.power_levels/" >/dev/null
PL=$(jq -c '.events_default=100' "$OUT")
c=$(sys PUT "/_matrix/client/v3/rooms/$R/state/m.room.power_levels/" "$PL"); expect 200 "freeze room" "$c"
expect 403 "member rcip-${P}1 is blocked in frozen room" "$(send 1)"

# 8. history is kept and readable after freezing
c=$(req "${TOKEN[1]}" GET "/_matrix/client/v3/rooms/$R/messages?dir=b&limit=20"); expect 200 "read history" "$c"
n=$(jq '[.chunk[]|select(.type=="m.room.message")]|length' "$OUT")
[ "$n" -ge 1 ] && echo "ok   history has $n message(s)" || { echo "FAIL history empty"; exit 1; }

# 9. syncUser for an inactive user: deactivate, keep their history
c=$(sys POST "/_synapse/admin/v1/deactivate/$(uid "${P}1")" '{"erase":false}')
expect 200 "deactivate rcip-${P}1 (history kept)" "$c"

echo "All checks passed. Room: $ROOM"
