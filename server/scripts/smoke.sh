#!/usr/bin/env bash
# End-to-end smoke test for a running Narada server. Exits 0 only if every check passes.
#
# Inside compose (compose.smoke.yaml) it needs no settings. From outside, point it at a
# server that has the dev admin key and token minting on:
#
#   NARADA_URL=http://localhost:4000 NARADA_WS_URL=ws://localhost:4000 scripts/smoke.sh
#
# Needs bash, curl, jq, coreutils (basenc, sha256sum, md5sum) and websocat.
set -euo pipefail

NARADA_URL=${NARADA_URL:-http://narada:4000}
NARADA_URL=${NARADA_URL%/}
case "$NARADA_URL" in
  https://*) default_ws="wss://${NARADA_URL#https://}" ;;
  *) default_ws="ws://${NARADA_URL#http://}" ;;
esac
NARADA_WS_URL=${NARADA_WS_URL:-$default_ws}
# The plaintext of the dev admin key whose sha256 is in compose.yaml.
SMOKE_ADMIN_KEY=${SMOKE_ADMIN_KEY:-ab27f13eb30ca9d3557c6385a8e8e543a12b2d5712a5ffca1f9a2f241860c5eb}

WORK=$(mktemp -d)
WS_PID=
cleanup() {
  [ -n "$WS_PID" ] && kill "$WS_PID" 2>/dev/null || true
  rm -rf "$WORK"
}
trap cleanup EXIT

STATUS=
BODY="$WORK/body.json"
STEP=

step() {
  STEP=$1
  printf '%s\n' "== $1"
}

fail() {
  printf 'FAIL (%s): %s\n' "$STEP" "$*" >&2
  if [ -s "$BODY" ]; then
    printf 'last status %s, body: ' "$STATUS" >&2
    head -c 1500 "$BODY" >&2
    printf '\n' >&2
  fi
  exit 1
}

uuid() { cat /proc/sys/kernel/random/uuid; }

# req METHOD PATH TOKEN [JSON_BODY]: sets STATUS and writes the response to $BODY.
req() {
  local method=$1 path=$2 token=$3 data=${4-}
  local args=(-sS -o "$BODY" -w '%{http_code}' -X "$method" -H 'Accept: application/json'
    -H "Authorization: Bearer $token")
  if [ -n "$data" ]; then
    args+=(-H 'Content-Type: application/json' --data "$data")
  fi
  STATUS=$(curl "${args[@]}" "$NARADA_URL$path") || fail "curl failed for $method $path"
}

expect_status() {
  [ "$STATUS" = "$1" ] || fail "expected HTTP $1, got $STATUS"
}

# expect_json FILTER DESCRIPTION: the jq filter must be true for the last response.
expect_json() {
  jq -e "$1" "$BODY" >/dev/null || fail "$2"
}

field() { jq -r "$1" "$BODY"; }

admin() { req "$1" "$2" "$SMOKE_ADMIN_KEY" "${3-}"; }

# --- 0. the server is up -------------------------------------------------------------

step "health"
STATUS=$(curl -sS -o "$BODY" -w '%{http_code}' "$NARADA_URL/health") || fail "no answer from $NARADA_URL"
expect_status 200

# --- 1. tokens and devices -----------------------------------------------------------

step "1. mint tokens and register devices"
ALICE=smoke-alice
BOB=smoke-bob

admin POST /admin/v1/tokens "$(jq -nc --arg s "$ALICE" '{subject: $s}')"
expect_status 201
ALICE_TOKEN=$(field .data.token)

admin POST /admin/v1/tokens "$(jq -nc --arg s "$BOB" '{subject: $s}')"
expect_status 201
BOB_TOKEN=$(field .data.token)

req PUT /api/v1/devices/current "$ALICE_TOKEN" '{"installation_id":"smoke-alice-device","platform":"web"}'
expect_status 200

req PUT /api/v1/devices/current "$BOB_TOKEN" '{"installation_id":"smoke-bob-device","platform":"web"}'
expect_status 200
BOB_DEVICE=$(field .data.id)

# --- 2. admin room upsert ------------------------------------------------------------

step "2. admin upsert of smoke-1"
admin PUT /admin/v1/rooms/by-key/smoke-1 "$(jq -nc --arg a "$ALICE" --arg b "$BOB" \
  '{kind: "group", name: "Smoke", members: [{subject: $a, role: "admin"}, {subject: $b}]}')"
expect_status 201
ROOM=$(field .data.id)
expect_json '.data.members | length == 2' "the room should have two members"

# --- 3. send and history -------------------------------------------------------------

step "3. alice sends, bob reads the history"
send_text() {
  req POST "/api/v1/rooms/$ROOM/messages" "$ALICE_TOKEN" \
    "$(jq -nc --arg b "$1" --arg c "$(uuid)" '{type: "text", body: $b, client_message_id: $c}')"
  expect_status 201
}

send_text "hello from alice"
MSG=$(field .data.id)
REV=$(field .data.revision)

req GET "/api/v1/rooms/$ROOM/history" "$BOB_TOKEN"
expect_status 200
jq -e --arg id "$MSG" '.data | map(.id) | index($id) != null' "$BODY" >/dev/null \
  || fail "bob's history should list the message"
jq -e '.data | map(.body) | index("hello from alice") != null' "$BODY" >/dev/null \
  || fail "bob's history should carry the body"

step "3b. room, preferences, inbox and user lookup"
req GET "/api/v1/rooms/$ROOM" "$BOB_TOKEN"
expect_status 200
MEMBER_IDS=$(jq -r '[.data.members[].user_id] | join(",")' "$BODY")
[ -n "$MEMBER_IDS" ] || fail "the room should list its members"

req PATCH "/api/v1/rooms/$ROOM/me" "$BOB_TOKEN" '{"notifications_muted":true,"archived":true}'
expect_status 200
expect_json '.data == {notifications_muted: true, archived: true}' "both preferences should be set"

req GET "/api/v1/inbox?archived=true" "$BOB_TOKEN"
expect_status 200
jq -e --arg id "$ROOM" '.data | map(.id) | index($id) != null' "$BODY" >/dev/null \
  || fail "the archived inbox should list the room"

req PATCH "/api/v1/rooms/$ROOM/me" "$BOB_TOKEN" '{"archived":false}'
expect_status 200

req PATCH "/api/v1/rooms/$ROOM/me" "$BOB_TOKEN" '{"archived":"true"}'
expect_status 400
expect_json '.error.details.reason == "invalid_preferences"' "a string boolean should be refused"

req GET "/api/v1/users?ids=$MEMBER_IDS" "$BOB_TOKEN"
expect_status 200
expect_json '.data | length == 2' "bob should be able to look up both members"

# --- 4. edit, reaction, stale revision -----------------------------------------------

step "4. edit with expected_revision, reaction, stale revision"
req PATCH "/api/v1/rooms/$ROOM/messages/$MSG" "$ALICE_TOKEN" \
  "$(jq -nc --argjson r "$REV" --arg o "$(uuid)" '{body: "hello (edited)", expected_revision: $r, operation_id: $o}')"
expect_status 200
NEW_REV=$(field .data.revision)
[ "$NEW_REV" -gt "$REV" ] || fail "the revision should grow after an edit ($REV -> $NEW_REV)"

req PUT "/api/v1/rooms/$ROOM/messages/$MSG/reaction" "$BOB_TOKEN" \
  "$(jq -nc --arg o "$(uuid)" '{emoji: "👍", present: true, operation_id: $o}')"
expect_status 200
expect_json '.data.present == true' "the reaction should be present"

req PATCH "/api/v1/rooms/$ROOM/messages/$MSG" "$ALICE_TOKEN" \
  "$(jq -nc --argjson r "$REV" --arg o "$(uuid)" '{body: "stale edit", expected_revision: $r, operation_id: $o}')"
expect_status 409
expect_json '.error.code == "stale_revision" and .error.status == 409' "a stale edit should answer stale_revision"
expect_json ".error.details.current_revision == $NEW_REV" "stale_revision should carry the current revision"

# --- 5. sync and events --------------------------------------------------------------

step "5. sync cursor and gap-free events"
req GET /api/v1/sync "$BOB_TOKEN"
expect_status 200
CURSOR=$(field .next_cursor)

for n in 1 2 3; do send_text "burst $n"; done

req GET "/api/v1/sync?cursor=$(jq -rn --arg c "$CURSOR" '$c|@uri')" "$BOB_TOKEN"
expect_status 200
jq -e --arg c "$CURSOR" '.next_cursor != $c' "$BODY" >/dev/null \
  || fail "the cursor page should move the cursor"
jq -e --arg id "$ROOM" '.data.rooms | map(.id) | index($id) != null' "$BODY" >/dev/null \
  || fail "the cursor page should return the changed room"

req GET "/api/v1/rooms/$ROOM/events?after_sequence=0&limit=200" "$BOB_TOKEN"
if [ "$STATUS" = 409 ]; then
  # The member's event floor is above 0: start just below it.
  expect_json '.error.code == "cursor_below_floor" and .error.status == 409' \
    "a replay below the floor should answer cursor_below_floor"
  FLOOR=$(field .error.details.floor_sequence)
  req GET "/api/v1/rooms/$ROOM/events?after_sequence=$((FLOOR - 1))&limit=200" "$BOB_TOKEN"
fi
expect_status 200
expect_json '.data | length >= 5' "bob should see the room's events"
expect_json '[.data[].sequence] as $s | $s == [range($s[0]; $s[0] + ($s | length))]' \
  "event sequences should be gap-free"

# --- 6. websocket --------------------------------------------------------------------

step "6. bob joins the room and inbox channels and receives alice's message"
req POST /api/v1/socket-ticket "$BOB_TOKEN" "$(jq -nc --arg d "$BOB_DEVICE" '{device_id: $d}')"
expect_status 200
TICKET=$(field .data.ticket)
BOB_USER_ID=$(field .data.user_id)
ENC=$(printf %s "$TICKET" | basenc --base64url | tr -d '=\n')

JOIN=$(jq -nc --arg t "room:$ROOM" '["1", "1", $t, "phx_join", {}]')
JOIN_INBOX=$(jq -nc --arg t "inbox:$BOB_USER_ID" '["2", "2", $t, "phx_join", {}]')
WS_OUT="$WORK/ws.out"
WS_ERR="$WORK/ws.err"
: >"$WS_OUT"
(
  printf '%s\n' "$JOIN"
  printf '%s\n' "$JOIN_INBOX"
  sleep 12
) | timeout 20 websocat -t -E \
  -H "Sec-WebSocket-Protocol: phoenix, base64url.bearer.phx.$ENC" \
  "$NARADA_WS_URL/socket/websocket?vsn=2.0.0" >"$WS_OUT" 2>"$WS_ERR" &
WS_PID=$!

wait_for_frame() {
  local filter=$1 tries=0
  while [ "$tries" -lt 100 ]; do
    tries=$((tries + 1))
    if jq -e "select($filter)" "$WS_OUT" >/dev/null 2>&1; then return 0; fi
    sleep 0.1
  done
  return 1
}

wait_for_frame '.[3] == "phx_reply" and .[2] == "room:'"$ROOM"'" and .[4].status == "ok"' \
  || fail "the room join was not acknowledged. websocat said: $(head -c 500 "$WS_ERR"); frames: $(head -c 500 "$WS_OUT")"
wait_for_frame '.[3] == "phx_reply" and .[2] == "inbox:'"$BOB_USER_ID"'" and .[4].status == "ok"' \
  || fail "the inbox join was not acknowledged. frames: $(head -c 500 "$WS_OUT")"

send_text "over the socket"
wait_for_frame '.[3] == "room.event"' \
  || fail "no room.event frame arrived. frames: $(head -c 800 "$WS_OUT")"
wait_for_frame '.[3] == "inbox.updated" and .[4].reason == "message.created" and .[4].room.id == "'"$ROOM"'"' \
  || fail "no inbox.updated frame arrived. frames: $(head -c 800 "$WS_OUT")"
kill "$WS_PID" 2>/dev/null || true
WS_PID=

step "6b. a connect without vsn=2.0.0 is refused"
if (sleep 1) | timeout 10 websocat -t -E \
  -H "Sec-WebSocket-Protocol: phoenix, base64url.bearer.phx.$ENC" \
  "$NARADA_WS_URL/socket/websocket?vsn=1.0.0" >"$WORK/v1.out" 2>"$WORK/v1.err"; then
  fail "a connect with vsn=1.0.0 should be refused"
fi

step "6c. a frame above 262,144 bytes closes the socket"
{
  printf '%s\n' "$JOIN"
  sleep 2
  head -c 300000 /dev/zero | tr '\0' a \
    | jq -Rsc --arg t "room:$ROOM" '["1", "3", $t, "message:send", {body: ., client_message_id: "smoke-too-large"}]'
  sleep 15
} | timeout 25 websocat -t -E -B 1000000 \
  -H "Sec-WebSocket-Protocol: phoenix, base64url.bearer.phx.$ENC" \
  "$NARADA_WS_URL/socket/websocket?vsn=2.0.0" >"$WORK/big.out" 2>"$WORK/big.err" &
WS_PID=$!
tries=0
while kill -0 "$WS_PID" 2>/dev/null; do
  tries=$((tries + 1))
  [ "$tries" -lt 100 ] || fail "the socket stayed open after a 300,000-byte frame"
  sleep 0.1
done
WS_PID=

# --- 7. attachments ------------------------------------------------------------------

step "7. upload with sha256 and md5, complete, attach, download"
FILE="$WORK/upload.bin"
head -c 4096 /dev/urandom >"$FILE"
SIZE=$(wc -c <"$FILE" | tr -d ' ')
SHA=$(sha256sum "$FILE" | cut -d' ' -f1)
MD5=$(md5sum "$FILE" | cut -d' ' -f1)

allocate() {
  req POST "/api/v1/rooms/$ROOM/uploads" "$ALICE_TOKEN" "$(jq -nc --argjson n "$SIZE" --arg s "$SHA" --arg m "$MD5" \
    '{files: [{filename: "smoke.pdf", content_type: "application/pdf", size_bytes: $n, checksum_sha256: $s, checksum_md5: $m}]}')"
  expect_status 201
  UPLOAD_ID=$(field '.data[0].id')
  UPLOAD_URL=$(field '.data[0].upload.url')
  UPLOAD_HEADERS=()
  while IFS= read -r line; do UPLOAD_HEADERS+=(-H "$line"); done \
    < <(jq -r '.data[0].upload.headers | to_entries[] | "\(.key): \(.value)"' "$BODY")
  [ "${#UPLOAD_HEADERS[@]}" -gt 0 ] || fail "the allocation returned no upload headers"
}

put_object() {
  PUT_STATUS=$(curl -sS -o "$WORK/put.out" -w '%{http_code}' -X PUT "${UPLOAD_HEADERS[@]}" \
    --data-binary "@$1" "$UPLOAD_URL") || fail "curl failed for the object PUT"
}

allocate
put_object "$FILE"
[ "$PUT_STATUS" = 200 ] || fail "the store answered $PUT_STATUS to the PUT: $(head -c 500 "$WORK/put.out")"

req POST "/api/v1/uploads/$UPLOAD_ID/complete" "$ALICE_TOKEN"
expect_status 200
expect_json '.data.state == "verified"' "the upload should be verified"

req POST "/api/v1/messages/$MSG/attachments" "$ALICE_TOKEN" \
  "$(jq -nc --arg u "$UPLOAD_ID" --arg o "$(uuid)" '{upload_session_ids: [$u], operation_id: $o}')"
expect_status 201
ATTACHMENT=$(field '.data[0].id')

req GET "/api/v1/attachments/$ATTACHMENT/download" "$BOB_TOKEN"
expect_status 200
DOWNLOAD_URL=$(field .data.url)
curl -fsS -o "$WORK/download.bin" "$DOWNLOAD_URL" || fail "the presigned download failed"
[ "$(sha256sum "$WORK/download.bin" | cut -d' ' -f1)" = "$SHA" ] \
  || fail "the downloaded bytes do not match the uploaded sha256"

# --- 8. a changed body is rejected by the store --------------------------------------

step "8. different bytes under the same signed headers"
OTHER="$WORK/other.bin"
head -c "$SIZE" /dev/urandom >"$OTHER"
allocate
put_object "$OTHER"
case "$PUT_STATUS" in
  4??) ;;
  *) fail "the store should reject a body that does not match the signed content-md5, got $PUT_STATUS" ;;
esac

req POST "/api/v1/uploads/$UPLOAD_ID/complete" "$ALICE_TOKEN"
expect_status 409
expect_json '.error.code == "upload_incomplete" and .error.status == 409' "complete should answer upload_incomplete"

# --- 9. suspension -------------------------------------------------------------------

step "9. suspend and unsuspend bob"
admin POST "/admin/v1/users/$BOB/suspend"
expect_status 200

req GET /api/v1/sync "$BOB_TOKEN"
expect_status 403
expect_json '.error.code == "account_suspended" and .error.status == 403' "a suspended user should get account_suspended"

admin POST "/admin/v1/users/$BOB/unsuspend"
expect_status 200

req GET /api/v1/sync "$BOB_TOKEN"
expect_status 200

printf '%s\n' "smoke: all checks passed"
