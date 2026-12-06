# Changelog

Every change to the `/api/v1` and `/admin/v1` contract is recorded under its feature level.
`GET /api/v1/server` reports the current `feature_level`. A level grows by one with each
additive change inside v1; a breaking change waits for `/api/v2`.

## Feature level 5

Additive changes inside v1.

- Every `/api/v1` route and every client socket event now has a rate limit class, where only
  send, reaction, upload and typing were limited before. `GET /api/v1/server` reports six
  more keys in `limits.rate_limits`, so it lists ten classes: `read`, `write`, `sync`,
  `socket_ticket`, `receipt` and `presence` join `send`, `reaction`, `upload` and `typing`.
  Defaults per user per minute per node are 600, 120, 120, 30, 600 and 60. An operator sets
  each one with `NARADA_RATE_LIMIT_<CLASS>`, and `0` turns it off.
- Every client operation can now answer `429` `rate_limited` with `Retry-After` and
  `details.retry_after`. The defaults leave room for recovery traffic: a cold-start sync, an
  event catch-up and receipts for an active group do not hit them.
- On the socket, a limited `typing` or `receipt:delivered` is dropped with an empty reply.
  Any other limited event replies `rate_limited`. See `protocol/realtime.md`.
- The admin API (`/admin/v1`) is not limited.

## Feature level 4

Additive changes inside v1.

- `GET /api/v1/server` gains `features`, always present, saying what this deployment has
  switched on. At this level it holds `attachments.enabled`, true when object storage is
  configured. A key appears only once the server can do what it describes, so a client
  treats a missing key as not available; later levels add keys.
- Fixes without a level change. A malformed socket frame now closes the connection with code
  1007 instead of crashing it (1011); `realtime.md` lists what counts as malformed. A string
  or object holding a NUL character (`\u0000`) in a request is refused with the field's usual
  error instead of a `500`, since PostgreSQL cannot store it. A `files` entry in
  `POST /api/v1/rooms/{room_id}/uploads` that is not an object is refused with
  `invalid_payload` instead of a `500`. `POST /admin/v1/rooms/{room_id}/messages` refuses a
  `client_message_id` that is not a UUID string, where any 16-character string got through
  and failed with a `500`. A NUL in a value taken from the URL path, such as the `subject` of
  `/admin/v1/users/{subject}/suspend`, is refused with the route's usual error instead of a
  `500`.

## Feature level 3

Additive changes inside v1.

- `POST /api/v1/rooms/{room_id}/messages/{message_id}/hide` hides a message for the caller
  only. It calls the same function as the `message:hide` socket event and returns the same
  errors. It returns `204` with no body, and repeating it returns `204` again. The transport
  matrix in `realtime.md` lists hide a message as HTTP and socket.
- A hide that is already stored adds no `message.hidden` sync entry and no `inbox.updated`
  event, so each message appears once in the caller's sync stream. Before this level every
  call added both.
- Incremental `GET /sync` pages gain `data.message_hides`, a list of `{room_id, message_id}`
  in sync order built from the `message.hidden` entries of the page. The room is still
  reported as changed. A second device removes the messages from its cache. Snapshot pages
  (`full_resync: true`) have `message_hides: []`.
- The first `GET /sync`, without a cursor, is now paged: rooms come in pages ordered by room
  id, `limit` applies (default 100, maximum 200), and `has_more` is true on every page but the
  last. This stays inside the existing `SyncPage` contract, so it is not a level change; a
  client that follows `next_cursor` while `has_more` is true already receives every room.

## Feature level 2

Additive changes inside v1.

- `POST /api/v1/rooms/{room_id}/messages` and the `message:send` socket event accept an
  optional `attachments` list of verified upload session ids, at most 10, each once. The
  server attaches them in the transaction that creates the message, so members never see a
  message without its files. A one-call send writes no `attachment.attached` event and does
  not touch `custom`. The separate attach route is unchanged.
- Errors are checked in this order: more than 10 ids is `invalid_request` with reason
  `too_many_attachments`; a non-list, a malformed id or a duplicate is `invalid_request` with
  reason `invalid_upload_ids`; a resend of the same request returns the original message and
  checks no sessions; `storage_not_configured` when storage is off; any session that is not
  the sender's, not in the room, not verified or already attached is `upload_invalid_state`
  and no message is created.
- The ids join the request fingerprint in client order and are left out when the list is
  empty, so requests without attachments keep their fingerprints. A retry with different ids
  is `operation_conflict`.
- Every message object gains `attachments`, a list of `{id, content_type, size_bytes,
  filename, metadata}` in the order the client sent them. The payloads of `message.created`
  and `message.edited` gain the same field. It is built from the active attachments when
  the message or event is read: a deleted attachment drops out, a deleted or redacted
  message shows `[]`, and events stored before this level carry the field too. This covers
  HTTP responses, `GET /rooms/{room_id}/history`, `GET /rooms/{room_id}/events`, search and
  the live `room.event` push.

## Feature level 1 (v0.1.0)

The first frozen contract.

- `GET /api/v1/server` reports `api_version`, `protocol_versions`, `feature_level`,
  `server_version` and every limit of the deployment: upload size and types, message
  bounds, request body size, room members, presence query size, history page size, socket
  frame and channel caps, and the per-minute rate limits. Clients read limits from it and
  never hardcode them.
- Operators set the upload size cap (`NARADA_UPLOAD_MAX_BYTES`), the allowed upload types
  (`NARADA_UPLOAD_ALLOWED_TYPES`) and the rate limits (`NARADA_RATE_LIMIT_SEND`,
  `_REACTION`, `_UPLOAD`, `_TYPING`) through environment variables. Boot stops with an
  error naming the variable when a value is invalid. A rate limit of `0` is off.
- The built-in upload type list gains HEIC, HEIF, video, more audio, plain text, zip and
  Office documents; `audio/m4a` is gone (send `audio/mp4`). A declared content type must be
  a lower-case `type/subtype` without parameters, or the upload is `file_type_not_allowed`.
- `file_too_large` carries `details.max_bytes`, the cap in force.
- Downloads are served inline only for JPEG, PNG, WebP, GIF, HEIC and HEIF images and for
  video and audio types. Everything else, including `image/svg+xml`, is an attachment.
- `docs/openapi.yaml` and `docs/openapi-admin.yaml` describe every `/api/v1` and `/admin/v1`
  operation with its request and response schemas and the error codes it can return.
  `docs/protocol/realtime.md` documents the socket, and a test keeps both in step with the
  router and the realtime event registry.
