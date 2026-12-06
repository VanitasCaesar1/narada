# Client quickstart

This walks through everything a client does, with `curl`, in about ten minutes: get a token,
register a device, read and send messages, and listen on the realtime socket. The requests follow
the flow of `server/scripts/smoke.sh`, which runs against every build.

You need a running server (see the README's Quickstart), `curl`, `jq`, and for the socket step
`websocat` or Node.js.

```sh
export NARADA_URL=http://localhost:4000
export ADMIN_KEY=<the admin key whose hash is in NARADA_ADMIN_API_KEYS>
```

The Compose stack of the README is set up for this guide: it uses `hs256` auth, has token
minting on, and its development admin key is the `SMOKE_ADMIN_KEY` of `server/scripts/smoke.sh`.
Never use it outside development.

## 1. Tokens

In a real application your backend signs users in and gives the client a JWT; see
[`host-integration.md`](host-integration.md). For this guide, let the admin API mint two:

```sh
admin() { curl -sS -H "Authorization: Bearer $ADMIN_KEY" -H 'Content-Type: application/json' "$@"; }

ALICE_TOKEN=$(admin -X POST $NARADA_URL/admin/v1/tokens -d '{"subject":"alice"}' | jq -r .data.token)
BOB_TOKEN=$(admin -X POST $NARADA_URL/admin/v1/tokens -d '{"subject":"bob"}' | jq -r .data.token)
```

Every client request sends the token and, when it has a body, `Content-Type: application/json`:

```sh
api() { # api TOKEN METHOD PATH [JSON]
  local token=$1 method=$2 path=$3
  shift 3
  curl -sS -X "$method" -H "Authorization: Bearer $token" -H 'Content-Type: application/json' \
    ${1:+--data "$1"} "$NARADA_URL$path"
}
```

## 2. Read the server's limits

```sh
api $BOB_TOKEN GET /api/v1/server | jq .data
```

It reports `api_version`, `feature_level`, `features` (what this deployment has switched on,
such as `attachments.enabled`) and every limit of this deployment: upload size and types,
message sizes, page sizes, socket frame size and the rate limits. Read limits from here;
never hardcode them.

## 3. Register the device

A device is one installation of your app. The socket needs one.

```sh
api $ALICE_TOKEN PUT /api/v1/devices/current '{"installation_id":"alice-laptop","platform":"web"}' | jq .data.id
BOB_DEVICE=$(api $BOB_TOKEN PUT /api/v1/devices/current '{"installation_id":"bob-laptop","platform":"web"}' | jq -r .data.id)
```

The call answers `200` and can be repeated: it updates the device. `installation_id` is a stable
id your app keeps for this installation.

## 4. Create a room (your backend)

Rooms and their members come from your backend, through the admin API. A client never creates
a room.

```sh
ROOM=$(admin -X PUT $NARADA_URL/admin/v1/rooms/by-key/quickstart-1 \
  -d '{"kind":"group","name":"Quickstart","members":[{"subject":"alice","role":"admin"},{"subject":"bob"}]}' \
  | jq -r .data.id)
```

`quickstart-1` is your own key for the room; the call returns `201` the first time and `200`
after that. The result is the room id, which is what clients use.

## 5. Send and read messages

Every send carries a `client_message_id` that you choose. It makes the send idempotent: if the
reply is lost, send the same request again and you get the same message.

```sh
MSG=$(api $ALICE_TOKEN POST /api/v1/rooms/$ROOM/messages \
  "{\"body\":\"hello from alice\",\"client_message_id\":\"$(uuidgen | tr A-Z a-z)\"}" | jq -r .data.id)

api $BOB_TOKEN GET /api/v1/rooms/$ROOM/history | jq '.data[].body'
```

History pages by `sequence`. `has_more` and `next_before_sequence` page backwards;
`after_sequence` pages forwards. See [`protocol/realtime.md`](protocol/realtime.md) for the
paging rules.

Edit a message with the revision you last saw. If someone else changed it, you get
`409 stale_revision` with `details.current_revision`:

```sh
api $ALICE_TOKEN PATCH /api/v1/rooms/$ROOM/messages/$MSG \
  "{\"body\":\"hello (edited)\",\"expected_revision\":1,\"operation_id\":\"$(uuidgen | tr A-Z a-z)\"}" | jq .data.revision
```

## 6. The inbox, preferences and users

```sh
api $BOB_TOKEN GET /api/v1/inbox | jq '.data[] | {id, name, unread_count}'

api $BOB_TOKEN PATCH /api/v1/rooms/$ROOM/me '{"notifications_muted":true,"archived":false}' | jq .data

IDS=$(api $BOB_TOKEN GET /api/v1/rooms/$ROOM | jq -r '[.data.members[].user_id] | join(",")')
api $BOB_TOKEN GET "/api/v1/users?ids=$IDS" | jq '.data[] | {user_id, display_name}'
```

A room object carries its members. `GET /users` returns the display name and avatar of anyone
who is or was in a room with you.

## 7. The realtime socket

The socket pushes new messages and room changes the moment they happen. The full protocol is
in [`protocol/realtime.md`](protocol/realtime.md); this is the short version.

1. Get a ticket. It is valid for 60 seconds, so fetch a fresh one for every connect:

   ```sh
   TICKET_JSON=$(api $BOB_TOKEN POST /api/v1/socket-ticket "{\"device_id\":\"$BOB_DEVICE\"}")
   echo "$TICKET_JSON" | jq .data
   ```

2. Connect to `socket_url` (a `ws` or `wss` address) followed by `/websocket?vsn=2.0.0`, and
   pass the ticket in the `Sec-WebSocket-Protocol` header.

3. Join `inbox:<user_id>` for every room's changes, and `room:<room_id>` for a room that is on
   screen.

With Node.js and the `phoenix` package:

```js
import { Socket } from "phoenix";

// POST /api/v1/socket-ticket with {device_id}; returns the `data` object.
const createSocketTicket = async () => {
  const response = await fetch(`${NARADA_URL}/api/v1/socket-ticket`, {
    method: "POST",
    headers: { Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
    body: JSON.stringify({ device_id: deviceId }),
  });
  return (await response.json()).data;
};

let current = await createSocketTicket();
const socket = new Socket(current.socket_url, {
  vsn: "2.0.0",
  // Called on every connect, so it must return the ticket string, not a Promise.
  authToken: () => current.ticket,
  reconnectAfterMs: (tries) => [1000, 2000, 5000][tries - 1] ?? 10000,
});
// A ticket is valid for 60 s and reusable in that time: fetch a fresh one whenever the socket closes.
socket.onClose(() => { createSocketTicket().then((next) => { current = next; }); });
socket.connect();

const inbox = socket.channel(`inbox:${current.user_id}`);
inbox.on("inbox.updated", ({ reason, room }) => console.log(reason, room.id, room.unread_count));
inbox.on("inbox.removed", ({ id, reason }) => console.log("removed", id, reason));
inbox.join().receive("error", (error) => console.error(error.code));

const room = socket.channel(`room:${roomId}`);
room.on("room.event", (event) => console.log(event.sequence, event.type));
room.join().receive("ok", (reply) => console.log("high water", reply.high_water_sequence));
```

With `websocat`, the same thing by hand (frames are `[join_ref, ref, topic, event, payload]`):

```sh
TICKET=$(echo "$TICKET_JSON" | jq -r .data.ticket)
ENC=$(printf %s "$TICKET" | basenc --base64url | tr -d '=\n')   # GNU coreutils; on macOS use: base64 | tr '+/' '-_' | tr -d '='
BOB_USER_ID=$(echo "$TICKET_JSON" | jq -r .data.user_id)
( printf '%s\n' "[\"1\",\"1\",\"room:$ROOM\",\"phx_join\",{}]" \
  "[\"2\",\"2\",\"inbox:$BOB_USER_ID\",\"phx_join\",{}]"; sleep 30 ) |
  websocat -t -E -H "Sec-WebSocket-Protocol: phoenix, base64url.bearer.phx.$ENC" \
  "ws://localhost:4000/socket/websocket?vsn=2.0.0"
```

While it runs, send a message as Alice from another terminal (step 5) and watch a
`room.event` and an `inbox.updated` frame arrive.

## 8. Handle errors

Every failure is one object, on HTTP and on the socket:

```json
{"error": {"code": "stale_revision", "message": "The message was changed; fetch its current revision.", "status": 409, "details": {"current_revision": 2}}}
```

Branch on `code`, and for a code you do not know, on `status`. The catalog, with what a client
does for each code, is in [`protocol/errors.md`](protocol/errors.md). Never branch on `message`
or on `details.reason`.

## 9. Stay in sync

A client keeps its local state correct with three calls, described in
[`protocol/realtime.md`](protocol/realtime.md):

- `GET /api/v1/sync` after connecting, and whenever the socket was away, for the inbox;
- `GET /api/v1/rooms/{room_id}/events?after_sequence=<cursor>` for the events a room channel
  missed;
- `GET /api/v1/rooms/{room_id}/history` to load messages.

The whole HTTP surface is described in [`openapi.yaml`](openapi.yaml); generate a client from it
or call it by hand.
