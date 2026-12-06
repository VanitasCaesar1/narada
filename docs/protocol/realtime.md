# Realtime protocol

The realtime socket pushes new messages, room changes, receipts, typing and presence to a
client, and takes the events that only make sense live. It is a standard Phoenix Channels
socket, so any Phoenix client works (phoenix.js, and the ports for Swift, Kotlin and Dart). This document is complete enough to write a client by hand.

Payloads are the named schemas of [`openapi.yaml`](../openapi.yaml), under
`components/schemas`. Errors are the objects of [`errors.md`](errors.md). The protocol
version is 1: `GET /api/v1/server` lists `protocol_versions`, and the room join reply carries
`protocol_version`.

## Contents

- [Connecting](#connecting)
- [Frames](#frames)
- [Topics and joining](#topics-and-joining)
- [Server events](#server-events)
- [Client events](#client-events)
- [Join replies](#join-replies)
- [Ordering, gaps and replay](#ordering-gaps-and-replay)
- [Inbox updates and sync](#inbox-updates-and-sync)
- [Room event types](#room-event-types)
- [Presence](#presence)
- [Idempotency](#idempotency)
- [Limits](#limits)
- [What other members can see](#what-other-members-can-see)

## Connecting

```text
client --GET /api/v1/server ------------------------> limits, feature_level
client --PUT /api/v1/devices/current ---------------> device
client --POST /api/v1/socket-ticket {device_id} ----> ticket (valid 60 s)
client --connect <socket_url>/websocket?vsn=2.0.0, ticket in the subprotocol
   join inbox:<user_id>     -> inbox.updated, inbox.removed
   join room:<room_id>      -> room.event, typing, receipt.read, receipt.delivered,
                               presence_state, presence_diff
   join presence:<user_id>  -> presence.updated
```

`<user_id>` in a topic is the Narada user id (`user_id` of the ticket response), not the host
`subject`.

**URL.** Take `socket_url` from the ticket response (a `ws` or `wss` address) and append
`/websocket?vsn=2.0.0`; phoenix.js appends `/websocket` itself. The `vsn=2.0.0` parameter is required. A connect without it, or with another version, is refused.
There is no long-poll transport.

**Ticket.** `POST /api/v1/socket-ticket` with `{"device_id": "<id>"}` returns a ticket. It is
valid for 60 seconds and can be used for more than one connect in that time. Always fetch a
fresh ticket before every connect and reconnect; never store one. The call needs the user's
JWT, so it fails with `unauthorized` when the JWT has expired and with `account_suspended` or
`device_revoked` when the user or device is blocked.

**Passing the ticket.** Send it in the `Sec-WebSocket-Protocol` header as two protocols:
`phoenix` and `base64url.bearer.phx.<base64url(ticket)>`, where `base64url` is the URL-safe
alphabet without padding. phoenix.js does this when you pass the ticket as `authToken` (a
function works too, which is the right choice for reconnects: it runs on every connect, so it
must return the ticket string, not a Promise). Do not put the ticket in the URL.

```js
import { Socket } from "phoenix";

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
```

**Connect failure.** A ticket that is expired, forged or for a revoked device, and a
suspended user, all end with the upgrade refused (HTTP 403, no body). Treat a refused connect
as: fetch a new ticket. If that call returns an error, it holds the real reason, and
`reauthenticate` or `give_up` rules from [`errors.md`](errors.md) apply. If it succeeds,
retry the connect with backoff.

**Heartbeat.** Send `[null, "<ref>", "phoenix", "heartbeat", {}]` every 30 seconds. The server
closes a connection that has been silent for 60 seconds. Phoenix clients do this for you.

**Reconnect.** After any close, reconnect with exponential backoff (start near 1 second,
double up to about 30 seconds) and random jitter, so a restart of the server does not bring
every client back in the same second. After the socket is back, rejoin the topics and run the
recovery steps below.

**Server-initiated close.** The server closes the socket, without a reason frame, when the
user is suspended or the device is revoked. The client reconnects like any other close; the
ticket call then returns `account_suspended` or `device_revoked`, and the client stops.

## Frames

The serializer is Phoenix V2: every frame is a JSON array
`[join_ref, ref, topic, event, payload]`. `join_ref` and `ref` are strings chosen by the
client (`null` for the heartbeat's join ref and for server pushes).

A text frame that is not such an array closes the connection with code 1007 (invalid frame
payload data): invalid JSON, a value that is not an array, an array without exactly five
elements, a `topic` or `event` that is not a string, or a `join_ref` or `ref` that is neither a
string nor `null`. This is a client bug, so do not resend the frame after a 1007 close.

| Frame | Direction | Meaning |
|---|---|---|
| `[join_ref, ref, topic, "phx_join", params]` | client to server | Join a topic. |
| `[join_ref, ref, topic, "phx_reply", {"status": "ok" \| "error", "response": {...}}]` | server to client | The answer to a join or an event. On `error`, `response` is the [error object](errors.md). |
| `[join_ref, ref, topic, "phx_leave", {}]` | client to server | Leave a topic. |
| `[join_ref, ref, topic, "phx_close", {}]` | server to client | The channel closed normally (for example after the member left the room). |
| `[join_ref, ref, topic, "phx_error", {}]` | server to client | The channel crashed. Rejoin with backoff. |
| `[null, ref, "phoenix", "heartbeat", {}]` | client to server | Keep the connection open. |

Client events are sent as `[join_ref, ref, topic, <event>, <payload>]` and answered by a
`phx_reply` with the same `ref`. Send compact JSON.

## Topics and joining

| Topic | Join params | Carries |
|---|---|---|
| `inbox:<user_id>` | none | Changes to the caller's rooms. Only the caller's own id is accepted (`forbidden` otherwise). |
| `room:<room_id>` | none (unknown params are ignored) | One room's events, receipts, typing and presence. The caller must be an active member. |
| `presence:<user_id>` | `activity` (required), `user_ids` (optional) | Presence of other users. Only the caller's own id is accepted. |

Join `inbox:` always, and `room:` only for rooms that are on screen. A socket can join at
most `socket_max_channels` topics (see `GET /server`); a join beyond that is refused. The inbox
topic covers every other room, so an app with 500 rooms still needs one channel for them.

A client joins `inbox:` first and then pages `GET /sync` (see
[Inbox updates and sync](#inbox-updates-and-sync)), so nothing that happens during recovery
is lost.

**Join errors that are final.** A `room_not_found` or `forbidden` join error will not go away
by retrying. phoenix.js schedules a rejoin after every join error, so call `leave()` on the
channel when you see either one. `invalid_request` on a presence join is final as well.

## Server events

Every event a client can receive, by topic. The payload names are schemas in
[`openapi.yaml`](../openapi.yaml). **Recovery** says how a client that missed the event gets
its effect back.

| Event | Topic | Payload | Recovery |
|---|---|---|---|
| `room.event` | `room:<room_id>` | `RoomEvent` | Replay with `GET /rooms/{room_id}/events`. |
| `typing` | `room:<room_id>` | `TypingEvent` | None. It is ephemeral and is not sent to the member who typed. |
| `receipt.read` | `room:<room_id>` | `ReceiptRead` | The `read_watermarks` of the room join reply. |
| `receipt.delivered` | `room:<room_id>` | `ReceiptDelivered` | The `receipts` of the message. |
| `inbox.updated` | `inbox:<user_id>` | `InboxUpdated` | `GET /sync`. |
| `inbox.removed` | `inbox:<user_id>` | `InboxRemoved` | `GET /sync` (its `removals`). |
| `presence.updated` | `presence:<user_id>` | `PresenceUpdated` | None. It has no sequence and can repeat; the join reply and `query` give the current state. |

Every payload on a room topic carries `room_id`.

Two more events come from Phoenix itself on a room topic, in the standard Phoenix Presence
format: `presence_state` (the full list of members who are online in the room, right after the
join) and `presence_diff` (joins and leaves). Apply them with `Presence.syncState` and
`Presence.syncDiff` of phoenix.js, or the equivalent of your client. Each entry is keyed by
user id and its `metas` carry `online_at` (an RFC 3339 timestamp) and `typing` (a boolean).
They are ephemeral.

## Client events

Events a client sends. The reply is the `response` of an `ok` `phx_reply`. For an operation
that exists on HTTP too, the reply is exactly the `data` object of the HTTP response.

| Event | Topic | Payload | Reply |
|---|---|---|---|
| `message:send` | `room:<room_id>` | `SendMessageRequest` (with optional `attachments`, up to 10 verified upload session ids) | `Message` |
| `message:edit` | `room:<room_id>` | `EditMessageRequest` plus `message_id` | `Message` |
| `message:delete` | `room:<room_id>` | `DeleteMessageRequest` plus `message_id` | `Message` |
| `reaction:set` | `room:<room_id>` | `SetReactionRequest` plus `message_id` | `ReactionResult` |
| `receipt:read` | `room:<room_id>` | `{"message_id"}` | `ReadState` |
| `receipt:delivered` | `room:<room_id>` | `{"message_id"}` | `{}` |
| `message:hide` | `room:<room_id>` | `{"message_id"}` | `{}` |
| `typing` | `room:<room_id>` | `{"typing": true \| false}` | `{}` |
| `query` | `presence:<user_id>` | `{"user_ids": [...]}` | `PresenceQueryReply` |
| `intent:set` | `presence:<user_id>` | `{"intent", "version"}` | `PresenceIntentReply` |
| `activity:set` | `presence:<user_id>` | `{"activity"}` | `PresenceActivityReply` |

The `inbox:` topic takes no client events.

A payload that is not a JSON object, for a known event, is `invalid_request`. An unknown event
is `invalid_request` too. A `message_id` that is missing, malformed or unknown is
`message_not_found`. All other errors are the same codes as on HTTP, with the same status and
the same `details`.

Which operations are on which transport:

| Transport | Operations |
|---|---|
| HTTP and socket | send, edit, delete, hide a message, reaction set, mark read |
| Socket only | `receipt:delivered`, `typing`, presence `query`, `intent:set`, `activity:set` |
| HTTP only | hide a room, mute and archive, history, event replay, sync, search, uploads and attachments, devices, reports, user lookup, server info |

**Typing.** Send `{"typing": true}` when the user starts typing and again every few seconds
while they keep typing; send `{"typing": false}` when they stop. The server stops showing
someone as typing when they send a message or disconnect. A repeated `false` and typing
beyond the `typing` rate limit are answered with `{}` and ignored, with no error.

## Join replies

**`room:<room_id>`** replies with `RoomJoinReply`, then pushes `presence_state`. After the
join, if `high_water_sequence` is greater than the client's cursor, replay from the cursor.
The reply's `read_watermarks` give every active member's read position.

**`inbox:<user_id>`** replies with `{}`.

**`presence:<user_id>`** takes `activity` (`active` or `idle`) and optionally `user_ids` (at
most `presence_query_max_user_ids` ids) and replies with `PresenceJoinReply`. The device is
the one the ticket proved; the join does not take a device id.

Join errors have the shape `{"status": "error", "response": <error object>}`. The codes are
`room_not_found` (also for a room the caller is not a member of), `forbidden` and
`invalid_request`.

## Ordering, gaps and replay

`room.event` carries a per-room `sequence` without gaps in the stored ledger. Events are
published in sequence order, but they travel through a cluster of servers, so a client can
receive a live event twice or out of order. Apply this rule:

1. Keep a cursor, the highest sequence applied. Apply a live event only when
   `sequence == cursor + 1`, then advance the cursor. Drop `sequence <= cursor`.
2. On a larger live `sequence`, buffer it (at most 500 events) for about 500 ms. If the gap
   is still open after that, page `GET /rooms/{room_id}/events?after_sequence=<cursor>` until
   `has_more` is false. Apply replay pages in order without checking contiguity. After each
   page, the cursor becomes `next_after_sequence`, and buffered live events at or below it are
   dropped.
3. An event whose `type` the client does not know still advances the cursor.
4. Live events include events for messages the caller has hidden with `message:hide` or `POST /rooms/{room_id}/messages/{message_id}/hide`; replay
   can leave them out. Filter live events by your own set of hidden messages. A sequence that
   replay skips is not promised to stay absent.
5. After a join, if the reply's `high_water_sequence` is above the cursor, replay from the
   cursor.

**Replay errors.**

- `cursor_below_floor` (409): the history before `details.floor_sequence` is no longer kept
  for the cursor. Reload the room from `GET /rooms/{room_id}/history` and restart the cursor
  from `details.floor_sequence`.
- `cursor_after_high_water` (409): the client is ahead of the server, for example after a
  restore. Drop cached events above `details.high_water_sequence`, set the cursor to it, and
  reload messages from history.

**Paging patterns.** There are two. A *Page* response (history with `before_sequence`,
search, inbox) sets its `next_*` cursor to null exactly when `has_more` is false. A *Log*
response (event replay, history with `after_sequence`, sync) never sets its resume position
to null: keep paging while `has_more` is true, and use the resume position the next time. An
`around_sequence` history page has `has_more: false` and both cursors null; page outward from
its first and last message.

When replay has `has_more: false`, `next_after_sequence` is the larger of the room's high
water mark and the last returned sequence, so a page whose newest events were all hidden from
the caller still reaches the high water mark.

**Read position.** Apply `receipt.read` as a monotonic maximum of `last_read_sequence`.

## Inbox updates and sync

`inbox.updated` carries the whole `Room` object, with its `version`, and a `reason`. Replace the
stored room when the pushed `version` is greater than or equal to the stored one, and drop
older pushes. `reason` is an open enum; an unknown reason means "replace the row". Known
reasons: `message.created`, `message.edited`, `message.deleted`, `message.hidden` (with
`message_id`, the hidden message), `receipt.read`, `membership.joined`, `membership.updated`,
`membership.left`, `mute.updated`, `archive.updated`, `room.updated`.

`inbox.removed` (`{id, reason, version}`) means the room left the caller's inbox. `reason` is
`left` (the membership ended) or `hidden` (the caller hid the room). Keep a tombstone
`{id, version}` for every `inbox.removed` and every entry of `removals` from sync, and ignore
any later `inbox.updated` for that room whose `version` is not greater than the tombstone.

**Recovery after a connect, a gap, or a long time offline:**

1. Join `inbox:<user_id>`.
2. Call `GET /api/v1/sync`. The first call has no cursor and returns the current rooms with
   `full_resync: true`. The snapshot is paged: rooms come in pages ordered by room id (`limit`
   defaults to 100, at most 200), each with `full_resync: true`. Call it again with
   `next_cursor` while `has_more` is true. The last page's `next_cursor` is an ordinary cursor
   from the moment the snapshot began, so changes made while you paged arrive on the next call.
   A room changed during paging can appear twice; its `version` makes the second copy safe.
3. Apply `data.rooms` as replacements and `data.removals` as removals (with tombstones). Remove
   each message listed in `data.message_hides` from the cache. After
   the last page of a full resync, drop stored rooms that the snapshot did not list.
4. Keep `next_cursor` for the next sync.
5. For every open room, replay its events from the cursor.

A snapshot cursor lives for one hour. A cursor the server cannot use is
`409 sync_cursor_expired` with empty `details`: expired (a snapshot cursor after one hour),
below the retained range, ahead of the server, signed with a rotated key, or issued to another
user. Start again at step 2 without a cursor. An array-valued `cursor` is `invalid_request`.

`removals[].reason` is `left` or `hidden`, an open enum like the event's. A hidden room is not
in the snapshot; a room hidden since the cursor is in `removals`, never in `rooms`. A new
non-silent message shows a hidden room again.

`message_hides` is `[{room_id, message_id}]` in sync order: the messages the caller hid since the
cursor, from any device. A message hidden twice appears once, because a repeated hide adds no
entry. The room of each entry is also in `rooms`. A snapshot has `message_hides: []`.

## Room event types

The 12 types of `room.event`. The payload of a type is the schema in the second column; the
third column lists its fields, all of which are always present. `type` is an open enum:
future versions can add types, and a client that does not know one advances its cursor and
otherwise ignores it. Fields added to a payload later are filled in for events stored
earlier.

| Type | Payload schema | Fields |
|---|---|---|
| `message.created` | `MessageCreatedPayload` | `id`, `room_id`, `sender_id`, `body`, `type`, `custom`, `silent`, `client_message_id`, `reply_to_id`, `edited_at`, `deleted_at`, `sequence`, `revision`, `last_event_sequence`, `created_at`, `redacted`, `attachments` |
| `message.edited` | `MessageEditedPayload` | `id`, `room_id`, `sender_id`, `body`, `type`, `custom`, `silent`, `client_message_id`, `reply_to_id`, `edited_at`, `deleted_at`, `sequence`, `revision`, `last_event_sequence`, `created_at`, `redacted`, `attachments` |
| `message.deleted` | `MessageDeletedPayload` | `id`, `room_id`, `sequence`, `revision`, `last_event_sequence`, `deleted_at` |
| `reaction.added` | `ReactionAddedPayload` | `message_id`, `user_id`, `emoji` |
| `reaction.removed` | `ReactionRemovedPayload` | `message_id`, `user_id`, `emoji` |
| `attachment.attached` | `AttachmentAttachedPayload` | `message_id`, `attachment_ids` |
| `attachment.deleted` | `AttachmentDeletedPayload` | `attachment_id`, `message_id` |
| `membership.joined` | `MembershipJoinedPayload` | `user_id`, `subject`, `role`, `display_name`, `avatar_url`, `generation`, `joined_sequence`, `left_sequence`, `history_start_sequence`, `room_id` |
| `membership.updated` | `MembershipUpdatedPayload` | `user_id`, `subject`, `role`, `display_name`, `avatar_url`, `generation`, `joined_sequence`, `left_sequence`, `history_start_sequence`, `room_id`, `changed` |
| `membership.profile_updated` | `MembershipProfileUpdatedPayload` | `user_id`, `subject`, `role`, `display_name`, `avatar_url`, `generation`, `joined_sequence`, `left_sequence`, `history_start_sequence`, `room_id` |
| `membership.left` | `MembershipLeftPayload` | `user_id`, `subject`, `role`, `display_name`, `avatar_url`, `generation`, `joined_sequence`, `left_sequence`, `history_start_sequence`, `room_id`, `cause`, `reason` |
| `room.updated` | `RoomUpdatedPayload` | `room_id`, `name`, `frozen`, `send_until`, `changed` |

Notes:

- `message.created` and `message.edited` carry the message without `reactions` and
  `receipts`. Those change only through `reaction.added`, `reaction.removed` and the receipt
  events. `message.deleted` clears a message's reactions without `reaction.removed` events.
- `attachments` of `message.created` and `message.edited` is a list of `{id, content_type,
  size_bytes, filename, metadata}` in client order. It is not stored in the event: the
  server fills it from the message's active attachments when the event is read or pushed, so
  a deleted attachment drops out, a redacted payload shows `[]`, and events stored earlier
  carry it too.
- Redaction: after an edit or a delete, `body` is null and `custom` is `{}` in the stored
  events of that message, and `redacted` is true.
- `membership.updated` is written when a visible field changes; `changed` lists the fields
  (today `role`). A change of a member's `send_blocked` alone writes no event: it shows up
  only as `send_blocked` errors.
- `membership.left` has `cause` (`left`, `removed` or `removed_by_host`; open) and `reason`,
  the host's optional free text for `removed_by_host`, otherwise null. A member whose
  membership ended receives its own `membership.left` as the last push of its room channel,
  and the channel then closes.
- `room.updated` lists in `changed` which of `name`, `frozen` and `send_until` changed.

## Presence

Presence has two parts.

**Room presence** is Phoenix Presence on `room:<room_id>`: who is online in the room and
whether they are typing (see [Server events](#server-events)).

**Account presence** is on `presence:<user_id>`. Each user has an *intent* chosen by the user
(`online`, `idle`, `dnd` or `offline`) and a *status* the server derives from the intent and
the devices that are connected. Two users see each other's presence while they share at least
one room in which both are active members. `presence.updated` pushes the latest state of one
user; it has no sequence and can repeat.

- `intent:set` takes the intent and the `version` the client last saw (0 for a new user). If
  another device changed the intent first, the reply is `version_conflict` with
  `details.intent` and `details.intent_version`: take those values and decide again.
- `activity:set` tells the server whether this device is `active` or `idle`. Send `idle` when
  the app is in the background.
- `query` returns the status of up to `presence_query_max_user_ids` users, leaving out those
  the caller may not see.

## Idempotency

Send, edit, delete, reaction set and attach each carry a client-chosen id
(`client_message_id` or `operation_id`). The server remembers the request that first used the
id:

- The same id with the same request returns the same result, on HTTP and on the socket, so a
  client can resend after a lost reply.
- The same id with a different request is `operation_conflict` (422).
- Use a fresh UUID for each new intent, and keep it when you retry. A request whose reply you
  never saw is safe to send again.
- An edit or delete also carries `expected_revision`. If someone else changed the message in
  between, the reply is `stale_revision` with `details.current_revision`: fetch the message
  and decide again.

## Limits

Read the numbers from `GET /api/v1/server`; do not hardcode them.

- `socket_max_frame_bytes`: the largest frame the server accepts. A larger frame closes the
  connection with code 1009. A message that obeys `message_body_max` and
  `message_custom_max_bytes` fits, if the client sends compact JSON. Check a send against these
  limits before sending, and never resend automatically after a 1009 close.
- `socket_max_channels`: the most topics one socket can join.
- `presence_query_max_user_ids`: the largest `user_ids` list of a presence join or `query`.
- `rate_limits`: requests per user per minute for the classes `send`, `reaction`, `upload`,
  `typing`, `read`, `write`, `sync`, `socket_ticket`, `receipt` and `presence` (`0` means
  unlimited). HTTP and socket requests of a class share one count. Socket events count as
  follows:

  | Event | Class |
  |---|---|
  | `message:send` | `send` |
  | `reaction:set` | `reaction` |
  | `typing` | `typing` |
  | `message:edit`, `message:delete`, `message:hide` | `write` |
  | `receipt:read`, `receipt:delivered` | `receipt` |
  | presence `query`, `intent:set`, `activity:set` | `presence` |

  Over the limit, an event replies `rate_limited` with `details.retry_after`, except
  `typing` and `receipt:delivered`: they are dropped and answered with `{}`, because clients
  resend both. A dropped `receipt:delivered` is covered by the next one.

## What other members can see

Every member object, `membership.*` payload and `GET /users` entry carries the user's host
`subject`, and every room object carries `external_key`. Any member of a room can read them.
Hosts should use opaque values for both and never put a secret or personal data in them.
