# Client API v1: one contract before the first public release

*   **Author:** Narada maintainers
*   **Status:** Approved
*   **Date:** 2026-12-06

--------------------------------------------------------------------------------

## Overview

Clients reach Narada through three entry points: the unversioned `/api` scope, `/api/v1`, and a Phoenix socket with three channel types. They grew at different times, so they disagree on error shapes, on how rooms are addressed, on which events carry a change, and on how a client recovers after a disconnect. No client, internal or external, uses the current routes or events, so changing the contract now needs no client migration.

This design defines and freezes the client contract for v0.1.0: one route prefix, one error object shared by HTTP and channels, one event name per ledger change with registered payloads, one ordering token per piece of client state, host user ids in member data, bounded and discoverable operator settings, and a hand-written OpenAPI 3.1 spec that every response, reply and push in the test suite is validated against. After v0.1.0 the compatibility policy in section 8 applies.

**Baseline.** `main` at `9bba510`, which already contains eight merged cleanup changes. Their effect on the public surface: inbox previews are the message text or a fixed label per message type; push notifications carry the fixed title "New message" and an empty body; device `platform` accepts any token matching `^[a-z0-9_-]{1,32}$`; presence is visible between users who share a room as active members; a member may hide a message in a frozen room or while send-blocked; attachment deletion failures are recorded as `storage_unavailable`; the unused `rooms.last_message_*` columns are gone.

### Terms

*   **Host**: the application that runs Narada for its users. Its backend mints user JWTs and calls the admin API.
*   **`subject`**: the host's id for a user (the JWT `sub`). Each deployment has one user issuer, so `subject` identifies a host user within the deployment.
*   **`user_id`**: Narada's id for a user (`users.id`, a UUID). Topics, messages, reactions, receipts and presence use it.
*   **System user**: a reserved Narada user (`00000000-0000-0000-0000-000000000001`, subject `system`) that sends system messages. It is never a room member.
*   **Admin-posted message**: a message sent through `POST /admin/v1/rooms/:room_id/messages`, as a system message or under a member's id.
*   **Ledger change**: a row in `room_events` with a per-room, gap-free `sequence`. The 12 types are listed in `Narada.Ledger.EventType` (section 4).
*   **Sync log**: the per-user log in `user_sync_states`/`user_sync_events` that says which rooms changed. Clients see it only through the opaque `GET /api/v1/sync` cursor.
*   **Inbox version**: the `version` integer on a room object. It increases per user and is only compared, never used for arithmetic.
*   **Feature level**: an integer in `GET /api/v1/server` that grows by one with each additive contract change inside v1.
*   **Socket ticket**: a signed token from `POST /api/v1/socket-ticket`, valid for 60 seconds and reusable within that time, sent as the Phoenix `authToken`.

## The Problem

An outside developer who wants to build a client, or an SDK, cannot do it from the repository today:

*   **Two route families.** Inbox, room details, mute, archive, hide, read, member removal and reports live under `/api`; history, edits, reactions, sync, devices, uploads and search live under `/api/v1`. Hide is `DELETE /api/rooms/:id`, which reads as "delete the room". Client paths accept a room UUID or the host's `external_key`; the socket accepts only the UUID.
*   **Four error shapes.** Client routes return `{"error":{"code":<integer>,"message":"<free text>"}}` with extra top-level fields on some routes; the admin API returns string codes with `details`; channels reply `{"reason":"<atom>"}`; an uncast id raises `Ecto.Query.CastError` and returns `{"errors":{"detail":"Bad Request"}}`. A channel reply carries no status, so a client has no fallback for an unknown code.
*   **Lenient input.** The endpoint parses form bodies and passes any other content type through, so `"true"` is accepted where a boolean is required. `Plug.MethodOverride` turns a POST with a `_method` body field into PUT, PATCH or DELETE on every route. Socket frames are unbounded and a client without `vsn` gets the V1 wire format. The presence join trusts a client-supplied `device_id`.
*   **Every change is broadcast more than once, and some to the wrong audience.** Each ledger change goes out as `room.event` and again under older names with atom-keyed payloads. `member.added`/`member.removed` duplicate membership events. `unread.updated` sends one member's unread count to the whole room. In a cluster, each `presence.updated` likely arrives once per node.
*   **Recovery cannot be implemented correctly.** `inbox.updated` carries no ordering token, so two pushes can arrive reversed. `high_water_sequence` means "last visible message" in the inbox and "ledger high water" in the join reply. The replay cursor stops below high water when the newest events were hidden, which produces false gaps. The sync cursor is opaque in one place and an integer in others; rotating `secret_key_base` would turn every cursor into a 400.
*   **Payloads that trap typed decoders.** `message.edited` carries `reactions: []` and wipes reactions in a client that replaces the object. There are four member shapes and two receipt shapes. Some keys appear only conditionally. The departed-member notice is a second shape under `inbox.updated`. Ledger payloads are stored jsonb written inline in four files.
*   **Rules left over from the first app.** A `silent` message can never be edited or deleted. Attaching writes both `custom.attachment_id` and `custom.attachment_ids`. A host removal writes `membership.revoked`. `client_message_id` is optional, so a client that omits it is never deduplicated. `custom` has no size bound.
*   **Clients see only Narada's user ids**, while the host addresses users by `subject`.
*   **Limits are compiled in and invisible.** Upload cap, upload types and rate limits change only by rebuilding, and a client learns these limits and the member cap only by failing.
*   **No client documentation.** The client flow exists only in code, and nothing checks responses against a schema.

## Goals

1.  Every client HTTP route is under `/api/v1`, takes UUID path parameters named for their resource, and accepts only `application/json` bodies. A malformed or unknown path value returns the matching `*_not_found` code.
2.  Every HTTP error (client and admin) is `{"error": {code, message, status, details}}` and every channel error reply is the inner object. Codes come from one catalog (`NaradaWeb.ErrorCodes`) that also gives each code a client action. One reason table drives `ErrorCodes.from_reason/1`, and a test fails if a client-reachable reason is unmapped.
3.  Each ledger change is broadcast once, as `room.event`, with a payload built by its registered type in `Narada.Ledger.EventType`. Every server event is sent through `NaradaWeb.Realtime`; no other module broadcasts to a client topic. `Devices.disconnect_user/2` and `disconnect_device/2`, which close sockets through the socket-id topic, are the one exception.
4.  Message rules: only system messages are immutable; clients may send `silent: true`; clients cannot send `type: "system"`; `client_message_id` is required on client sends; `body` is at most 10,000 code points and `custom` at most 16,384 bytes; attachments are listed only in `custom.attachment_ids`.
5.  HTTP and channel send, edit, delete and reaction parse input with the same code (`NaradaWeb.MessageParams` on `NaradaWeb.Params`), enforce the same checks in the same order, and follow the published idempotency semantics.
6.  Every membership removal writes one event type, `membership.left`, with one payload shape.
7.  Member payloads carry `subject`, and a client can look up `subject`, display name and avatar for any user it shares or shared a room with.
8.  Operators can set the upload size, upload types and rate limits through validated environment variables, and clients read every limit from `GET /api/v1/server`.
9.  Each piece of client state has one ordering token and one recovery path: `sequence` for room events, `version` for inbox items, the opaque cursor for sync. The rules are in `realtime.md` and each has a test.
10. `docs/openapi.yaml` (client), `docs/openapi-admin.yaml`, `docs/protocol/realtime.md`, `docs/protocol/errors.md` (with `errors.json`), `docs/client-quickstart.md`, `docs/host-integration.md` and `docs/changelog.md` exist. Tests fail when a route, catalog code or channel event is missing from the docs or extra in them, and when a response body, channel reply or push in the test suite does not validate against its schema.

## Non-Goals

*   New client features: creating rooms or direct chats from clients, more roles, blocks, message requests.
*   Raising the member cap above 100. The inbox fan-out costs O(members²) per send; raising the cap needs that rework first. If it comes, the cheaper lever is to drop `members` from group room objects.
*   Inbox pagination. The inbox already returns `has_more: false` and reserves `limit` and `cursor`, so adding them is non-breaking for generated SDKs too.
*   Webhooks, push adapters, localised preview text, policy overrides through environment variables, host-locked messages (Alternative F), renaming tables or removing `rooms.external_key`.
*   **Deferred, additive later (not wire-breaking):** catch-up events inside the room join reply (joins already ignore unknown params); inbound per-socket rate limits; a `stream_epoch` to detect database restores; contiguous replay with stubs for hidden messages; `hidden_message_ids` in `/sync`; sliding-sync room lists and positions computed from room streams; `RateLimit`/`RateLimit-Policy` headers, whose syntax changed three times between drafts -07 and -12; `ETag`/304 on GETs; an AsyncAPI 3.0 file; UUIDv7 ids; StreamData property tests.
*   **Deferred internal work (no wire change):** encode-once broadcasts on channel topics; splitting `Narada.Chat` behind a `defdelegate` facade and adding Boundary; moving the inbox fan-out off the request path; presence `get_by_key/2` and node metadata; converting the remaining `Repo.transaction` calls and `{:ok, _} =` sites; Elixir 1.20 with blocking Credo; telemetry spans; swapping Jason for `JSON` (only after the fingerprint has its own canonical encoder); Dialyzer and a `Narada.Scope` struct [section 8 of the brief].

## Critical User Journeys (CUJs)

### CUJ 1: A developer builds a client from the docs alone

*   **Given**: a running Narada, a host backend that mints JWTs, and only the repository's `docs/`.
*   **When**: the developer follows `docs/client-quickstart.md`: `GET /api/v1/server`, `PUT /api/v1/devices/current`, `POST /api/v1/socket-ticket`, connect with `vsn=2.0.0`, join `inbox:<user_id>`, page `GET /api/v1/sync`, join `room:<room_id>`, send a message, handle a rejected edit.
*   **Then**: every request and response is in `docs/openapi.yaml`, every channel event, reply and frame is in `docs/protocol/realtime.md`, and every error code received is in `docs/protocol/errors.md` with its client action.

### CUJ 2: A client handles errors with one code path

*   **Given**: a client that sends messages over both HTTP and the socket.
*   **When**: a send is refused because the room is frozen, once over `POST /api/v1/rooms/:room_id/messages` and once over `message:send`.
*   **Then**: HTTP returns `403 {"error":{"code":"room_frozen","message":"The room is read-only.","status":403,"details":{}}}` and the channel reply is `{"status":"error","response":{"code":"room_frozen","message":"The room is read-only.","status":403,"details":{}}}`. A code the SDK does not know is handled by its `status` class.

### CUJ 3: A host app shows who is in a room

*   **Given**: host users `u-17`, `u-42` and `u-55`; `u-17` and `u-42` share a direct room, and `u-17` and `u-55` were in a group that `u-55` has left.
*   **When**: the client of `u-17` loads `GET /api/v1/rooms/:room_id` for the direct room, and later renders an old group message from `u-55`.
*   **Then**: the member entries carry `subject: "u-42"` and `subject: "u-17"`, and `GET /api/v1/users?ids=<u-55 user_id>` returns `subject: "u-55"`.

### CUJ 4: An operator tunes limits and clients follow

*   **Given**: a deployment that needs 100 MiB video uploads, any file type, and a higher send rate.
*   **When**: the operator sets `NARADA_UPLOAD_MAX_BYTES=104857600`, `NARADA_UPLOAD_ALLOWED_TYPES=*`, `NARADA_RATE_LIMIT_SEND=120` and restarts.
*   **Then**: `GET /api/v1/server` reports the new limits; a 200 MiB upload is refused with `file_too_large` and `details.max_bytes: 104857600`; an SVG upload is accepted but downloaded as an attachment, never inline.

### CUJ 5: A mobile client recovers after a long disconnect

*   **Given**: a client with cached rooms, a stored sync cursor, per-room `sequence` cursors and stored inbox versions, offline for a day.
*   **When**: it fetches a fresh ticket, reconnects, joins `inbox:<user_id>`, pages `GET /api/v1/sync` until `has_more` is false, then joins the rooms on screen and replays each from its cursor.
*   **Then**: it ends with no lost or duplicated message, no stale unread count (older `inbox.updated` pushes are ignored by `version`), left rooms marked read-only and hidden rooms dropped by `removals[].reason`, and no replay loop when its newest events were hidden.

## Technical Plan (Architecture)

### 1. Routes and HTTP conventions

All client routes move under `/api/v1`, behind `AuthPlug`. The unversioned `/api` scope is deleted.

| Method and path | Replaces | Body or query | Success |
|---|---|---|---|
| `GET /api/v1/server` | new | | `200 {data: server}` (section 6) |
| `GET /api/v1/inbox` | `GET /api/inbox`, `/api/inbox/archived` | `?archived=true\|false` (default `false`) | `200 {data: [room], has_more: false, next_cursor: null}` |
| `GET /api/v1/rooms/:room_id` | `GET /api/rooms/:id` | | `200 {data: room}` |
| `PATCH /api/v1/rooms/:room_id/me` | `PATCH /api/rooms/:id/mute`, `/archive` | `{notifications_muted?, archived?}` (booleans) | `200 {data: {notifications_muted, archived}}` |
| `POST /api/v1/rooms/:room_id/hide` | `DELETE /api/rooms/:id` | | `200 {data: {hidden: true}}` |
| `POST /api/v1/rooms/:room_id/read` | `POST /api/rooms/:id/read` | `{message_id}` | `200 {data: read_state}` |
| `DELETE /api/v1/rooms/:room_id/members/:user_id` | `DELETE /api/groups/:id/members/:user_id` | the caller's own `user_id` means leave | `204` |
| `POST /api/v1/messages/:message_id/reports` | `POST /api/messages/:id/report` | `{reason?}` (default `"unspecified"`) | `201 {data: report}` |
| `GET /api/v1/users` | new | `?ids=<uuid>,<uuid>` (1 to 100) | `200 {data: [user]}` |

*   **Existing `/api/v1` routes** keep their paths with parameters renamed (`/rooms/:room_id/...`, `/uploads/:upload_id/complete`, `/attachments/:attachment_id`, `/messages/:message_id/attachments`). Their behaviour changes only as listed in this design. `PUT /devices/current` returns `200 {data: device}` on create and update. `PATCH /devices/current/checkpoints` takes `{installation_id, delivered_room_sequences?: [{room_id, sequence}]}` and `DELETE /devices/current` takes `{installation_id}`. `installation_id` is a required string of 1 to 128 characters parsed with `Params` (`:string`). A missing or invalid one is `invalid_request` with reason `:invalid_installation_id`; an unknown one is `device_not_found`. `last_applied_sync_sequence` is removed from the body, the device object and the `devices` table, because clients never see a sync integer.
*   **Shapes** are defined once in section 5 (`room`, `member`, `message`, `read_state`, `report`, `user`, `device`).
*   **Request bodies** must be `Content-Type: application/json`. `Plug.Parsers` runs with `parsers: [:json]`, `length: 1_000_000` and no `pass`. Another content type is `415 unsupported_media_type`; a larger body is `413 payload_too_large`. `Plug.MethodOverride` is removed and `Plug.Session` moves to the `/dev` pipeline. Body fields must already have their JSON type; query parameters are strings parsed by `NaradaWeb.Params` (section 3).
*   **CORS** adds `access-control-expose-headers: retry-after, x-request-id`, so browsers can read both.
*   **Success bodies.** Every 2xx JSON body is `{"data": ...}`; paging fields are siblings of `data`.
*   **Two paging patterns**. Every list response has `has_more`.

    | Pattern | Used by | Rule |
    |---|---|---|
    | **Page** | history `before_sequence`, search, inbox | `next_<x>` (`next_before_sequence`, `next_cursor`) is null exactly when `has_more` is false |
    | **Log** | events replay, history `after_sequence`, sync | the resume position (`next_after_sequence`, `next_cursor`) is never null; keep paging while `has_more` is true |

    History returns a `HistoryPage` (below); the cursor of the other direction is null. An `around_sequence` page returns `has_more: false` and both cursors null; clients page outward from its first and last message. History accepts only `before_sequence`, `after_sequence` and `around_sequence` as cursors. `limit` is 1 to 100 (default 50) on history and events, 1 to 50 (default 25) on search, 1 to 200 (default 100) on sync. `limit` is parsed as an integer and then clamped to its range; anything that is not an integer is `invalid_request` with `details.reason: "invalid_limit"` on all four.
*   **Events replay**. When `has_more` is false, `next_after_sequence` is `max(epoch high water, last returned sequence)`, so a page whose newest events were all hidden from the caller still reaches high water. While `has_more` is true it is the last returned sequence.
*   **History and events parameters and pages.** History and events accept an optional `generation` (non-negative integer, `Params`, reason `:invalid_generation`); an unknown epoch is `room_not_found`. `HistoryPage` is `{data, has_more, next_before_sequence, next_after_sequence, history_start_sequence, history_end_sequence, membership_generation}`. `EventsPage` is `{data, has_more, next_after_sequence, high_water_sequence, event_floor_sequence, membership_generation}`. `SearchPage` is `{data, has_more, next_cursor, context}`; the search query parameters `q`, `cursor`, `author_id`, `from`, `to`, `type`, `around_message_id`, `limit` and the `context` schema are listed in `openapi.yaml`.
*   **History `after_sequence` pages** follow the same rule as replay: while `has_more` is true, `next_after_sequence` is the last returned sequence; when `has_more` is false, it is `max(epoch high water, last returned sequence, request cursor)`.
*   **`GET /api/v1/sync`** returns `{data: {rooms: [room], removals: [{id, reason, version}]}, full_resync, next_cursor, has_more}`.
    *   `next_cursor` is opaque. The body has no `high_water_sequence` or `floor_sequence`.
    *   `removals[].reason` is `left` or `hidden` (an open enum). It comes from the sync entry: `membership.left` gives `left`, `room.hidden` gives `hidden`.
    *   A hidden membership is not a room in `/sync`. The full snapshot leaves out memberships with `hidden_at` set. A changed room whose membership is hidden is returned in `removals` with reason `hidden`, never in `rooms`. The inbox fan-out skips members whose membership is hidden. A non-silent message un-hides the room first and is then pushed as usual.
    *   `full_resync: true` may come with `has_more: true`. Clients keep paging and evict rooms missing from the snapshot only after the last page. v0.1 still returns one page.
    *   Every unusable string cursor returns `409 sync_cursor_expired` with empty `details`: expired, below the floor, above high water, a bad signature (for example after rotating `secret_key_base`), or another user's. The client then calls `/sync` without a cursor. An array-valued `cursor` is `invalid_request` (`invalid_cursor`). `cursor_after_high_water` is used only on room events.
*   **UUID-only rooms.** `Chat.get_room/1` casts its argument with `Ecto.UUID.cast/1` and returns `nil` for a non-UUID. `Chat.resolve_room/1` is deleted; every client controller and `preference_context/3` use `get_room/1`; `Chat.remove_member/3` casts first. The admin API keeps `get_room_by_external_key/1`.
*   **`PATCH /me`** requires at least one key. An empty body, a non-boolean (including `"true"`) or an unknown key is `invalid_request` (`invalid_preferences`). `Chat.update_member_preferences(room_id, user_id, prefs)` authorizes every requested action first, then applies them in one `Repo.transact/2`, appends the existing sync entries and sends one `inbox.updated` (reason `archive.updated` when `archived` is present, else `mute.updated`). If any action is not permitted, nothing changes.
*   **Hide stays separate** because it is not a toggle: it clears `archived_at`, appends a `room.hidden` sync entry and has no undo.
*   **`GET /users`** is served by `Chat.list_related_users(caller_id, ids)`. `ids` is 1 to 100 comma-separated UUIDs; missing, empty, more than 100 or malformed is `invalid_request` (`invalid_user_ids`); duplicates are removed. It returns the caller, the system user, and every user `u` for which `EXISTS (SELECT 1 FROM room_members a JOIN room_members b ON a.room_id = b.room_id WHERE a.user_id = caller AND b.user_id = u)` over all membership epochs of both users, with no requirement that the epochs overlap; other ids are left out, so unknown and unrelated ids look the same. `display_name` and `avatar_url` come from `users`. It reuses `Accounts.users_by_ids/1` and `Narada.Presence.cast_user_ids/2`, made public.

### 2. Errors

**Error object.** Every HTTP error is

```json
{"error": {"code": "room_frozen", "message": "The room is read-only.", "status": 403, "details": {}}}
```

and every channel error reply, join errors included, is the inner object. `status` is the HTTP status of the code on both transports, so a client that does not know a `code` handles it by its `status` class. `message` is a fixed English sentence from the catalog that never includes request values. Data that used to sit beside `error` moves into `details`. An error body that does not parse (for example a proxy's 502 page) is mapped by SDKs to `code: "unknown"` with the HTTP status.

**`details`** is one `ErrorDetails` schema: every key optional, unknown keys allowed. Keys: `reason`, `fields`, `current_revision`, `floor_sequence`, `high_water_sequence`, `max_members`, `max_bytes`, `retry_after`, `intent`, `intent_version`. New keys in `details` or in the error object are non-breaking (section 8).

**`details.fields`** is `[{field, code, message, limit}]`. `field` is the attribute name; `code` is an open enum derived from Ecto's `validation:` and `kind:` metadata: `required`, `too_long`, `too_short`, `invalid_format`, `not_allowed` (inclusion, exclusion), else `invalid`. `limit` is the integer bound for length errors and null otherwise; `message` is diagnostic.

**Catalog.** `NaradaWeb.ErrorCodes` holds, per code: status, message, client action and meaning. `mix narada.gen.errors` writes the `## Codes` table of `docs/protocol/errors.md` (columns `Code | Status | Client action | Message | Meaning`) and `docs/protocol/errors.json` (an array of the same records, for SDK codegen). `error_catalog_test.exs` fails when either file differs from what the task would write.

| Client action | Codes |
|---|---|
| `fix_request` | `invalid_request`, `validation_failed`, `operation_conflict`, `reserved_type`, `upload_incomplete`, `file_too_large`, `file_type_not_allowed`, `invalid_size`, `invalid_checksum`, `verification_mismatch`, `unsupported_media_type`, `payload_too_large`, `not_acceptable` |
| `retry_after` | `rate_limited` (wait `details.retry_after` seconds) |
| `retry_backoff` | `internal`, `auth_unavailable`, `storage_unavailable` (honour `Retry-After` when present) |
| `reauthenticate` | `unauthorized`, `device_revoked` |
| `resync` | `cursor_below_floor`, `cursor_after_high_water`, `sync_cursor_expired` |
| `refetch` | `stale_revision`, `version_conflict`, `message_deleted`, `upload_invalid_state` |
| `give_up` | every `*_not_found` and `not_found`, `forbidden`, `not_permitted`, `room_frozen`, `send_window_closed`, `send_blocked`, `edit_window_closed`, `delete_window_closed`, `account_suspended`, `system_message`, `member_limit`, `last_admin`, `direct_members_fixed`, `storage_not_configured`, and the admin-only codes |

**Unknown codes.** An SDK that meets a code it does not know acts by `status`: 401 `reauthenticate`, 429 `retry_after`, 5xx `retry_backoff`, any other 4xx `give_up`.

**Mechanism**. One data table in `ErrorCodes`, `@reasons`, lists `{reason_key, code, details_fun}` where `reason_key` is an atom or `{tag, arity}` for a tagged tuple. `from_reason(reason) :: {code :: atom, details :: map}` is generated from it:

1.  A reason whose key is in the table takes its code and its details from the table, so bare `:rate_limited` and `{:version_conflict, intent, version}` keep theirs.
2.  Admin controllers call `from_reason(reason, :admin)`, which additionally maps the atoms in `@admin_reasons` (`:token_mint_disabled`, `:kind_mismatch`, `:user_suspended`, `:sender_required`, `:sender_not_member` and the catalog atoms admin controllers return today) to themselves. `from_reason/1` has no identity rule.
3.  Anything else renders `internal` and is logged.

`error_catalog_test.exs` checks that the table is total: every entry names a catalog code, every non-Phoenix client code is reachable from some entry, and `from_reason/1` returns `internal` (never raises) for terms not in the table. The regex scan of `lib/narada` and `lib/narada_web` stays as a backstop (Risks). No compile-time macro (Alternatives).

The domain returns a distinct reason per resource; no client-reachable path returns bare `:not_found`. Client controllers use `action_fallback NaradaWeb.FallbackController` and return `{:error, reason}`; channels call `from_reason/1` and render with `NaradaWeb.ErrorJSON.error/2`. `AuthPlug`, the `RateLimit` plug and Phoenix-level errors render through the same function. New and touched domain code uses `Repo.transact/2` and `with` that return named reasons, not `{:ok, _} =` assertions, so a failure cannot become a reasonless 500.

**Which client error is which.**

*   `invalid_request` (400): a missing body or query parameter, a wrong JSON type, `null` in a request, a malformed cursor or non-target id, an unknown channel event. `details.reason` is the reason atom as a string. Phoenix-level `invalid_request` (unparsable JSON) has empty `details`.
*   `validation_failed` (422): only `Ecto.Changeset` failures, with `details.fields`.
*   **Malformed ids.** A path parameter that is not a UUID is an unknown id and returns its `*_not_found` code. A `room:` topic that is not a UUID returns `room_not_found`. An `inbox:` or `presence:` topic that is not the caller's own user id returns `forbidden`. A body field naming the target of the request (`message_id` in `POST /rooms/:room_id/read` and in the channel's `message:*`, `reaction:set` and `receipt:*` events, and `around_message_id` on search) follows the path rule: missing, malformed, unknown or in another room is `message_not_found` on both transports. Any other malformed id in a body or query is `invalid_request`.
*   **Non-members get `room_not_found`**, never `forbidden`, on HTTP and on `room:` joins. Membership checks return `:not_member` (mapped to `room_not_found`); ownership checks keep `:forbidden`. `Policy.authorize/4` returns `:not_member` for a nil or inactive member. `Chat.remove_member/3` checks the actor's active membership (`:not_member`, so `room_not_found`) before it looks up the target (`:target_not_member`, so `user_not_found`).
*   `forbidden` (403): a member edits or deletes a message it does not own, or joins another user's `inbox:` or `presence:` topic. Deleting another user's attachment is `attachment_not_found`; attaching to another user's message is `message_not_found`.
*   `not_permitted` (403): Policy does not grant the action to the member's role in this room kind. `send_blocked` (403): the host set `send_blocked` on the membership.
*   A receipt for a message in another room or one the caller cannot see is `message_not_found`.

**New client catalog codes** (codes already in the catalog stay): `message_not_found`, `upload_not_found`, `attachment_not_found`, `device_not_found` (404); `forbidden`, `not_permitted`, `room_frozen`, `send_window_closed`, `send_blocked`, `edit_window_closed`, `delete_window_closed`, `account_suspended`, `device_revoked` (403); `invalid_request` (400); `stale_revision`, `cursor_below_floor`, `sync_cursor_expired`, `upload_incomplete`, `upload_invalid_state`, `version_conflict`, `cursor_after_high_water` (409); `message_deleted`, `system_message`, `reserved_type`, `file_too_large`, `file_type_not_allowed`, `invalid_size`, `invalid_checksum`, `verification_mismatch` (422); `rate_limited` (429); `auth_unavailable`, `storage_unavailable`, `storage_not_configured` (503); Phoenix-level `not_found` (404), `not_acceptable` (406), `payload_too_large` (413), `unsupported_media_type` (415).

**Admin-visible changes in v0.1.0** (recorded in `docs/changelog.md` and the README admin table): the error object gains `status`; `operation_conflict` changes from 409 to 422; an admin key failure is `unauthorized` with "Missing, invalid or expired credentials."; `member_limit` gains `details.max_members` and the number-free message; admin members come from `MemberJSON.admin_member/1`; host removal writes `membership.left` with `cause: removed_by_host`; admin message bodies get the section 3 size bounds; timestamps use the six-digit form.

**Reason table.** Every reason that can reach a client and needs a mapping or details:

| Domain reason | Code | Status | Details |
|---|---|---|---|
| `:not_member` (new) | `room_not_found` | 404 | |
| `:target_not_member` (new; `remove_member/3` target not active) | `user_not_found` | 404 | |
| `:invalid_around_message` | `message_not_found` | 404 | |
| `:room_not_found`, `:message_not_found`, `:user_not_found`, `:upload_not_found`, `:attachment_not_found`, `:device_not_found` | same name | 404 | |
| `:forbidden`, `:not_permitted`, `:send_blocked`, `:account_suspended` | same name | 403 | |
| `:room_frozen` (renamed from `:frozen`), `:send_window_closed` (from `:expired`) | same name | 403 | |
| `:edit_window_closed`, `:delete_window_closed` (replace `:too_old`; Policy picks by action) | same name | 403 | |
| `:device_revoked`; socket ticket for an inactive or unknown device | `device_revoked` | 403 | |
| `:missing_token`, `:invalid_token`, `:invalid_issuer`, `:invalid_audience`, `:invalid_algorithm`, `:invalid_expiration`, `:not_yet_valid`, `:invalid_subject`, `:invalid_issued_at` | `unauthorized` | 401 | |
| `:auth_unavailable`, `:auth_not_configured` (401 today) | `auth_unavailable` | 503 | |
| `:invalid_cursor`, `:invalid_limit`, `:invalid_payload`, `:invalid_reaction`, `:invalid_filter`, `:invalid_checkpoint`, `:invalid_operation_id`, `:invalid_expected_revision`, `:invalid_reply`, `:invalid_silent`, `:invalid_file_count`, `:too_many_attachments`, `:invalid_upload_ids`, `:invalid_user_ids`, `:invalid_user_id`, `:invalid_intent`, `:invalid_version`, `:invalid_activity`, `:invalid_dm_members`, `:invalid_preferences`, `:invalid_generation`, `:invalid_installation_id`, `:too_many_user_ids`, `:invalid_device_id`, `:unknown_event` | `invalid_request` | 400 | `reason` |
| `%Ecto.Changeset{}` | `validation_failed` | 422 | `fields` |
| `{:stale_revision, rev}` | `stale_revision` | 409 | `current_revision` |
| `:operation_conflict` | `operation_conflict` | 422 | |
| `{:history_floor, f}`, `{:event_floor, f}` | `cursor_below_floor` | 409 | `floor_sequence` |
| `{:after_high_water, hw}` (room events only) | `cursor_after_high_water` | 409 | `high_water_sequence` |
| `:sync_cursor_expired` (every unusable sync cursor) | `sync_cursor_expired` | 409 | |
| `:message_deleted` (from `:already_deleted`), `:system_message` (from `:managed`), `:reserved_type` (from `:managed_message`) | same name | 422 | |
| `{:member_limit, max}` (replaces `:member_limit`, `:too_many_members`) | `member_limit` | 409 | `max_members` |
| `:last_admin` | `last_admin` | 409 | |
| `:not_group` | `direct_members_fixed` | 409 | |
| `{:file_too_large, max}` (from `:too_large`) | `file_too_large` | 422 | `max_bytes` |
| `:file_type_not_allowed` (from `:unsupported_mime`), `:invalid_size`, `:invalid_checksum`, `:verification_mismatch` | same name | 422 | |
| `:upload_incomplete` | `upload_incomplete` | 409 | |
| `:upload_invalid_state` (upload sessions; replaces their `:invalid_state` and `Repo.rollback(:invalid_upload_session)`) | `upload_invalid_state` | 409 | |
| `{:version_conflict, intent, version}` (`Presence.upsert_intent/3`) | `version_conflict` | 409 | `intent`, `intent_version` |
| `:rate_limited` | `rate_limited` | 429 | `retry_after` |
| `:storage_unavailable`, `:storage_not_configured` | same name | 503 | |

`?archived` uses `:invalid_filter`; unsuffixed history cursors and an array-valued sync cursor use `:invalid_cursor`; every non-integer `limit` uses `:invalid_limit`; a missing `client_message_id` uses `:invalid_operation_id`.

**Reasons that never reach a client** stay out of the table and are allow-listed in the scan: `:exists` (admin upsert race, retried), `:bad_digest` (in-memory storage), `:invalid` (socket ticket verification, refuses the connect), `:expired` (token verification inside `sync.ex`, converted to `:sync_cursor_expired`), `:already_member` (retried in `add_new_member`), attachment-deletion `:invalid_state` (seen only by `DeletionWorker`), `:operation_corrupt` and `:sync_append_failed` (both `internal`), `:object_missing` (renamed from `:not_found` in `Storage` adapters and `EventDispatcher`), `:no_jwks`, `:token_expired`, `:token_not_yet_valid`, `:missing_claim` (converted inside `Narada.Auth`), and `:http_status` (S3 adapter).

`Attachments.attach/4` names a reason in every `else` clause (today `{:error, :error}` or `{:error, false}` leak): malformed `operation_id` is `:invalid_operation_id`, malformed `message_id` is `:message_not_found`, malformed upload ids are `:invalid_upload_ids`, a session that is missing, not the caller's or not completed is `:upload_invalid_state`. Admin-only codes keep their statuses: `token_mint_disabled` (403), `kind_mismatch` (409), `user_suspended` (409), `sender_required` (422), `sender_not_member` (422).

**Phoenix-level errors** render the error object through `ErrorJSON.render/2`: unknown route `not_found`, unparsable body (including `Ecto.Query.CastError`, which `phoenix_ecto` maps to 400) `invalid_request`, `not_acceptable`, `payload_too_large`, `unsupported_media_type`, any other 4xx `invalid_request`, any 5xx `internal`. The CORS preflight refusal (403, empty body) is exempt and documented.

**Retry signals.** `rate_limited` sends `Retry-After` (integer seconds left in the current one-minute window, at least 1) and the same value in `details.retry_after`. The 503 codes send `Retry-After: 5`. Fixed windows admit up to twice the limit across a window boundary, per node; this is documented. Over-limit `typing` events are dropped and replied `ok`.

**Socket connect failures** carry no error object: Phoenix only reports a refused connection. `realtime.md` tells clients to call `POST /api/v1/socket-ticket` after a refused connect; that call returns the reason (`unauthorized`, `account_suspended`, `device_revoked`).

### 3. Messages and parameters

*   **Check order for edit and delete:**
    1.  The room exists and the caller is a member (`room_not_found`), then the message exists in that room (`message_not_found`).
    2.  Operation lookup in `Ledger.prepare/6`: a known `operation_id` with the same request replays the first result and skips every later check; with a different request it is `operation_conflict`.
    3.  System message (`system_message`). 4. Ownership (`forbidden`). 5. Already deleted (`message_deleted`).
    6.  Policy (`not_permitted`, `room_frozen`, `send_window_closed`, `send_blocked`, `edit_window_closed`, `delete_window_closed`). 7. Revision (`stale_revision`).
*   **Only system messages are immutable.** `managed_message?/1` becomes `system_message?/1`. An admin-posted message under a member's id belongs to that member.
*   **Clients may send `silent: true`**, which suppresses the unread increment, the push and the un-hiding of the room, as for admin-posted messages. A client sending `type: "system"` gets `reserved_type`.
*   **Size bounds** (`Narada.Chat.Message.changeset/2`, both transports and the admin API, `validation_failed` on failure). `body` is at most 10,000 Unicode code points (`validate_length(:body, max: 10_000, count: :codepoints)`; today it counts graphemes, which bounds nothing in bytes). `custom` is at most 16,384 bytes as its compact JSON encoding (`byte_size(Jason.encode!(custom))`, new `validate_custom_size/1`; today `custom` is only checked to be a map). Both bounds are reported by `GET /api/v1/server` and keep a maximal message under the socket frame cap (section 4).
*   **Strict parameter parsing**. `NaradaWeb.Params` holds the primitives every controller and channel uses: `fetch(params, key, type, opts)` returning `{:ok, value} | {:error, reason}`, with types `:uuid`, `:boolean`, `:integer`, `:pos_integer`, `:string`, `:map`, `{:enum, values}` and `{:uuid_list, max}`, and options `required:`, `default:`, `reason:` and `source: :body | :query`. Body values must already have their JSON type (`is_boolean`, `is_integer`, a binary matching `^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$`, which `get_room/1` and the `room:` topic parsing apply before casting too; upper-case input is refused); `null` is rejected; query values are parsed from strings (`"true"`, `"false"`, digits). Ecto casting is not used here because `Ecto.Type.cast(:boolean, "1")` and `cast(:integer, "3")` succeed ([Ecto.Type](https://ecto.hexdocs.pm/Ecto.Type.html)). Controllers pass `Map.merge(conn.body_params, conn.path_params)` for body fields and `conn.query_params` for query fields; `conn.params` is not used. `Params` is used for `PATCH /me`, read, devices, `GET /users`, `?archived`, every `limit`, the presence events and `NaradaWeb.MessageParams`.
*   **`NaradaWeb.MessageParams`** builds on `Params` and returns domain structs from `Narada.Chat.MessageParams` (domain modules; the domain already calls `NaradaWeb.Endpoint`, and this design adds runtime calls into `NaradaWeb.Realtime` and the JSON modules, accepted until Boundary is added):

    | Function | Accepts | Returns |
    |---|---|---|
    | `send(map)` | `client_message_id` (UUID, required), `body` (string or absent), `type` (string, default `"text"`), `custom` (object, default `{}`), `silent` (boolean, default `false`), `reply_to_id` (UUID or absent) | `{:ok, %MessageParams.Send{}}` |
    | `edit(map, message_id)` | `operation_id` (UUID, required), `expected_revision` (JSON integer ≥ 1, required), `body` (string) | `{:ok, %MessageParams.Edit{}}` |
    | `delete(map, message_id)` | `operation_id`, `expected_revision` as above | `{:ok, %MessageParams.Delete{}}` |
    | `reaction(map, message_id)` | `operation_id` (UUID, required), `emoji` (string), `present` (boolean) | `{:ok, %MessageParams.Reaction{}}` |

    Reasons: `:invalid_payload` (not an object, or a wrong type not listed here), `:invalid_silent`, `:invalid_reply`, `:invalid_operation_id` (missing or malformed `client_message_id` or `operation_id`), `:invalid_expected_revision` (a digit string is refused on both transports), `:invalid_reaction`. Unknown keys are ignored (HTTP merges path params into the map). `message_id` comes from the path or the channel payload and follows the path-id rule (section 2). Each struct has `@type t` and `fingerprint_input/1`, which returns a string-keyed map of these keys only, leaving out any key that is absent (`nil`) or equal to its default (`type: "text"`, `custom: {}`, `silent: false`): Send `body, type, custom, silent, reply_to_id`; Edit `message_id, body, expected_revision`; Delete `message_id, expected_revision`; Reaction `message_id, emoji, present`. `client_message_id` and `operation_id` are never included; `operation_type` is compared separately by `Ledger.inspect_operation/6`. A field added later enters the map only when it differs from its default, so v0.1.0 fingerprints stay valid. Admin sends build `%MessageParams.Send{}` directly with the required `client_message_id` they already validate.
*   **Who checks what**. `MessageParams` checks JSON types only. `Chat.send_message/3`, `edit_message/6`, `delete_message/5` and `set_reaction/6` take the structs (with `@spec`) and keep the database checks: `reserved_type` for `type: "system"` and `:invalid_reply` for a missing or deleted reply target. The `attrs[:key] || attrs["key"]` fallbacks and `stringify_keys/1` in `send_message/3`, `check_public_message_attrs/1`, `validate_reply/2`, `send_server_message/3` and `message_multi/6` are deleted. `edit_message/6` returns `{:error, changeset}` from `Repo.transact/2` instead of raising through `Repo.update!/1`.
*   **Idempotency**. Published in `realtime.md` and the spec:
    *   `client_message_id` (send) and `operation_id` (edit, delete, reaction, attach) share one namespace per user and room. They are remembered for at least 30 days; today nothing prunes `client_operations`, and any future pruning job must keep that minimum.
    *   Only successes are recorded (`Ledger.record_operation/3` writes it inside the successful transaction). A request that failed is evaluated again on retry. A retry after the caller left the room returns `room_not_found`, because membership is checked first. Any future pruning job must also keep `messages(room_id, sender_id, client_message_id)` replays working.
    *   A replay returns the original status (`201` for send) and the resource in its current state.
    *   A concurrent duplicate waits on the room row lock and then replays, so there is no in-flight error.
    *   "Same request" means equal normalized parameters: `Ledger.fingerprint(MessageParams.fingerprint_input(struct))`, so `{"body":"x"}` equals `{"body":"x","silent":false}` and unknown keys do not count. A different request is `operation_conflict` (422).
    *   The fingerprint is stored, so its bytes are pinned by golden-vector tests; a change would turn retries into false conflicts.
*   **Attachments** are listed in `custom.attachment_ids` only.

### 4. Realtime and recovery

```text
client --GET /api/v1/server ------------------> limits, feature_level
client --PUT /api/v1/devices/current ---------> device
client --POST /api/v1/socket-ticket {device_id}--> ticket (60 s, reusable)
client --connect /socket/websocket?vsn=2.0.0, authToken = ticket
   join inbox:<user_id>     -> inbox.updated, inbox.removed
   join room:<room_id>      -> room.event, typing, receipt.delivered, receipt.read,
                               presence_state, presence_diff
   join presence:<user_id>  -> presence.updated
(<user_id> in topics is Narada's user_id, not the subject)
```

**Socket rules**.

*   `endpoint.ex`: `socket "/socket", NaradaWeb.UserSocket, auth_token: true, longpoll: false, websocket: [serializer: [{Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}], max_frame_size: 262_144]`. `vsn=2.0.0` is required; a client without it no longer gets the V1 format (Phoenix defaults a missing `vsn` to `1.0.0`).
*   `UserSocket`: `use Phoenix.Socket, max_channels_per_transport: 100`. `realtime.md` says: join only the rooms on screen; `inbox:` covers the rest.
*   **Frame cap derivation.** A maximal inbound send is a `body` of at most 120,000 bytes fully escaped, `custom` of at most 98,304 bytes fully escaped, plus under 2 KB of other fields: about 220 KB, below the 262,144-byte cap. Raising it later is non-breaking; lowering it is not. `realtime.md` tells SDKs to send compact JSON, to check sends against the `/server` limits first, and never to resend automatically after a 1009 close.
*   The presence join no longer takes `device_id`; `PresenceChannel` tracks `socket.assigns.device_id`, which the ticket proved.

**One emitter**. `NaradaWeb.Realtime` is the only module that sends to a client topic. It has one function per server event, `room_event/2`, `typing/3`, `receipt_read/2`, `receipt_delivered/2`, `inbox_updated/3`, `inbox_removed/3` and `presence_updated/2`, plus `server_events/0` and `client_events/0` (per topic). Each function renders its payload through the section 5 JSON module (string keys), so what is broadcast is what the client receives. Every room-topic payload carries `room_id`. `presence_state` and `presence_diff` come from `Phoenix.Presence`; the registry declares them but does not emit them. Emission sites: `Chat` (receipts, inbox), `Ledger.EventDispatcher` (room events), `RoomChannel` (typing, through `broadcast_from!`), `Presence.Dispatcher` (presence). The channels keep their internal `chat:room:<id>` and `chat:inbox:<id>` subscriptions and push what arrives. A per-channel `handle_info` filter would not work: `typing`, `presence_diff` and `presence.updated` are fastlane broadcasts that never reach `handle_info` ([Phoenix.Channel](https://phoenix.hexdocs.pm/Phoenix.Channel.html)).

**Ledger event types**. `Narada.Ledger.EventType` lists the 12 types: `message.created`, `message.edited`, `message.deleted`, `reaction.added`, `reaction.removed`, `attachment.attached`, `attachment.deleted`, `membership.joined`, `membership.updated`, `membership.profile_updated`, `membership.left`, `room.updated`. Each type has one payload builder (string keys, timestamps through `Narada.Timestamp`) and every `Ledger.insert_event` call goes through it. `RoomEvent.changeset/2` adds `validate_inclusion(:type, EventType.all())`. `EventType.render(type, payload)`, called by `NaradaWeb.RoomEventJSON` for replay and live pushes, fills defaults for fields added after v0.1.0. Redaction also writes `"redacted": true` into the stored payload (`jsonb_build_object('body', NULL, 'custom', '{}'::jsonb, 'redacted', true)`); this is the one allowed row rewrite. `EventType.render/2` defaults `redacted` to `false`. Stored payloads change additively only and rows are never rewritten except by redaction (section 8). Payload rules:

*   `message.created` and `message.edited` carry the message without `reactions` and `receipts`; aggregates change only through `reaction.*` events. `message.deleted` clears a message's reactions without `reaction.removed` events.
*   `reaction.added`/`reaction.removed` carry `{message_id, user_id, emoji}` without `op`.
*   `membership.*` carry the section 5 member object; `membership.left` adds `cause` and `reason`.
*   Every `membership.*` payload is the section 5 member object plus `room_id`. `membership.updated` adds `changed` (an open enum: `role`), and is written only when a client-visible field changes. A change of `send_blocked` alone writes no ledger event; it reaches clients only as `send_blocked` errors. `room.updated` is `{room_id, name, frozen, send_until, changed}`, with `changed` an open enum of those field names. `attachment.attached`/`attachment.deleted` and `message.deleted` list their exact fields in the `## Room event types` table of `realtime.md`.

**Delivery, ordering and gaps**. `room.event` has a gap-free per-room `sequence`. One node publishes in sequence order under the room lock, but dispatch runs in whichever process committed, on any libcluster node, and Erlang orders messages only per sender pair, so live events may repeat and may arrive out of order. The client rule, in `realtime.md`:

1.  Live pushes: apply an event only when `sequence == cursor + 1`, then advance the cursor; drop `sequence <= cursor`.
2.  On a larger live `sequence`, buffer it (at most 500 events) for about 500 ms (Telegram's window, [core.telegram.org/api/updates](https://core.telegram.org/api/updates)). If the gap is still open, page `GET /rooms/:room_id/events?after_sequence=<cursor>` until `has_more` is false. Replay pages are applied in order without a contiguity check. After each page the cursor becomes `next_after_sequence`, and buffered live events at or below it are dropped.
3.  An unknown `type` still advances the cursor.
4.  Live events include those for messages the caller hid; replay may skip them. Clients filter live events by their hidden set. Skipped sequences in replay are not promised to be permanent (contiguous replay is deferred).

**Room join.** `RoomChannel.join/3` subscribes to the room topic before it reads `Ledger.join_metadata/2` (today it reads first), so an event committed during the join is pushed or covered by the reply's `high_water_sequence`. After a join, if `high_water_sequence > cursor`, the client replays from its cursor. `cursor_below_floor`: reload from `GET /history` and restart from `details.floor_sequence`. `cursor_after_high_water`: drop cached events above `details.high_water_sequence`, set the cursor to it, and reload messages from `GET /history`. Joins ignore unknown params, which keeps a later `after_sequence` join param additive. `room_not_found` and `forbidden` join errors are terminal: phoenix.js schedules a rejoin on every join error, so the SDK must call `leave()`. `receipt.read` is applied as a monotonic maximum of `last_read_sequence`.

**Membership removal.** Leave, removal by a room admin and removal by the host write one `membership.left` through one function, `Chat.end_membership/4`, written with `Repo.transact/2` and `with`:

*   Ledger payload: the member object plus `cause` (`left` | `removed` | `removed_by_host`) and `reason` (the host's optional free-text reason, 1 to 64 characters, for `removed_by_host`; otherwise `null`). `actor_id` is the member, the room admin, or the system user.
*   Sync entry: `%{"removed" => true, "generation" => g, "cause" => c}`. `changed_rooms/1` turns it into `removals: [{id, reason: "left", version}]`.
*   `membership.revoked` is no longer written. `member.added` and `member.removed` are no longer broadcast: every post-creation add writes `membership.joined`, and founding members learn about a new room through `inbox.updated`.
*   A removed member's room channel pushes the `membership.left` `room.event` whose `payload["user_id"]` is its user, then closes.

**Inbox updates**.

*   `inbox.updated` is `{reason, message_id, room}`: `room` is the section 5 room object, `message_id` is the hidden message for reason `message.hidden` and null otherwise. One schema per event name.
*   `inbox.removed` is `{id, reason, version}` with `reason` `left` or `hidden`, the same values as `removals[].reason`. It replaces the departed member's special-shape `inbox.updated` and the `room.hidden` reason. It is published directly on `inbox_topic(user_id)`, because `broadcast_inbox_update/3` skips members who have left.
*   Every room object carries `version`, the user's sync high water. `Sync.versions/1` reads it in one batched `user_sync_states` query **before** the room data is read, in the fan-out, `/inbox` and `/sync` alike, so a room object is never older than its `version`. A client replaces its stored room only when `version >= stored` and drops older pushes. A client keeps a tombstone `{id, version}` for each `inbox.removed` and each `removals[]` entry, and ignores any later `inbox.updated` for that room whose `version` is not greater than the tombstone.
*   `unread.updated` is removed: it sent one member's unread count to the whole room, and the reader already gets `inbox.updated` with reason `receipt.read`, which carries `unread_count` and `last_read_sequence`.
*   The `message.hidden` sync entry stores `{"message_id"}`, so the user's other devices learn which message to drop.
*   Reasons (an open enum; an unknown reason means "replace the row"):

    | Emitted today | Event and reason from PR 8 | Recipients |
    |---|---|---|
    | `message.new`, `message.updated`, `message.deleted` | `inbox.updated` `message.created`, `message.edited`, `message.deleted` | every active member whose membership is not hidden (a non-silent message un-hides first) |
    | `message.hidden` | `inbox.updated` `message.hidden` (with `message_id`) | the member who hid it |
    | `receipt.read` | `inbox.updated` `receipt.read` | the reader |
    | `room.created`, `member.added` | `inbox.updated` `membership.joined` | founding members, the added member |
    | `membership.updated`, `mute.updated`, `archive.updated`, `room.updated` | `inbox.updated`, unchanged | as today |
    | (not emitted) | `inbox.updated` `membership.left` | every remaining member whose membership is not hidden |
    | (not emitted) / `room.hidden` | `inbox.removed` `left` / `hidden` | the departed member / the member who hid the room |

*   Recovery order: join `inbox:`, then page `GET /sync` until `has_more` is false (subscribe first, as Zulip does, [zulip.com/api/register-queue](https://zulip.com/api/register-queue)). The inbox join reply stays `{}`.

**Presence**. `Narada.Presence.Dispatcher` sends with `Endpoint.local_broadcast/3`. Each node's `Phoenix.Presence` already delivers `presence_diff` to local subscribers (verified in Phoenix 1.8.17, see Verification notes), and intent changes reach every node's dispatcher through `PubSub.broadcast`, so a cluster-wide re-broadcast multiplied each notice by the node count. `presence.updated` carries the latest state, has no sequence and may repeat. The dispatcher takes `viewer_ids` (default `&Chat.presence_viewer_ids/1`) and `status` (default `&Presence.status/1`) options, so a two-node test can run without a database. Room presence uses the Phoenix `presence_state`/`presence_diff` format, documented with a pointer to phoenix.js `Presence.syncState`/`syncDiff`.

**Removed inputs.** `reaction:toggle` (use `reaction:set`), the presence join keys `watch` (use `user_ids`) and `device_id`. Each channel ends with `handle_in/3` clauses that reply `invalid_request`: reason `invalid_payload` for a known client event whose payload is not an object, `unknown_event` otherwise (RoomChannel's existing catch-all is modified; InboxChannel and PresenceChannel gain one).

**Transport matrix.** Send, edit, delete, reaction set and read are on HTTP and the socket. `message:hide`, `receipt:delivered`, `typing` and the presence events `query`, `intent:set`, `activity:set` are socket-only. Hide-room, mute, archive, history, replay, sync, search, uploads, devices, reports, user lookup and server info are HTTP-only. Channel edits and deletes require `operation_id` and `expected_revision` (from PR 6); `Chat.edit_message/4`, `delete_message/3` and `toggle_reaction/4` are deleted.

**Socket replies.** For an operation on both transports, the channel `ok` reply equals the HTTP `data` object, built by the same JSON function: the message for `message:send`, `message:edit` and `message:delete`; `{state, present}` for `reaction:set`; `read_state` for `receipt:read`. `typing`, `message:hide` and `receipt:delivered` reply `{}`; presence `query` replies `{users}`, `intent:set` replies `{intent, version, status}`, `activity:set` replies `{activity, status}`.

**Recovery per server event** (a column in `realtime.md`): `room.event` by replay; `inbox.updated`/`inbox.removed` by `/sync`; `receipt.*` by the room join reply (`read_watermarks`); `typing`, `presence_*` ephemeral. `protocol_version` in the room join reply stays `1`.

### 5. Wire shapes and host user ids

**One JSON module per wire shape**, the Phoenix 1.8 convention ([JSON and APIs](https://phoenix.hexdocs.pm/json_and_apis.html)). Each module declares `@type t` for its shape and one public function per shape; controllers call `render/3`, channels and `NaradaWeb.Realtime` call the same functions, so "channel reply equals HTTP `data`" holds by construction.

| Module | Shapes | Replaces |
|---|---|---|
| `NaradaWeb.MessageJSON` | `message/1` | `Chat.message_json/1` |
| `NaradaWeb.MemberJSON` | `member/1`, `admin_member/1` (adds `send_blocked`) | the wire uses of `member_payload/1`, `inbox_member_payload/1`, `room_json`'s inline map, `Admin.Payload.member/2` |
| `NaradaWeb.RoomJSON` | `room/1`, `join_reply/1`, `read_state/1` | `Chat.inbox_json/1`, `RoomController.room_json/2`, `Ledger.join_metadata/2`'s map |
| `NaradaWeb.RoomEventJSON` | `event/1` | `Ledger.event_json/1` |
| `NaradaWeb.ReceiptJSON` | `receipt/1`, `watermark/1` | `receipts_json`, `receipt_payload` |
| `NaradaWeb.DeviceJSON`, `AttachmentJSON`, `ReportJSON`, `UserJSON`, `PresenceJSON`, `ServerJSON`, `ErrorJSON` | one function per shape | controller-local builders |

Shape decisions:

*   **One `member`**: `{user_id, subject, role, display_name, avatar_url, generation, joined_sequence, left_sequence, history_start_sequence}`; the admin API adds `send_blocked`. Other members' read positions come only from `read_watermarks` (room join reply) and `receipt.read`. The room object keeps the caller's own `last_read_sequence`.
*   **One `room`**, used by `/inbox`, `/sync`, `inbox.updated` and `GET /rooms/:room_id` (today `room_json` is a strict subset): `{id, kind, external_key, name, last_message_at, last_message_preview, last_message_sender_id, last_message_sequence, high_water_sequence, unread_count, last_read_sequence, membership_generation, history_start_sequence, notifications_muted, archived, hidden, version, members, policy}`. `high_water_sequence` is the ledger high water (or `left_sequence` for an ended epoch), the same meaning as in the join and read replies; the old value (last visible message, or `history_start_sequence - 1`) moves to `last_message_sequence`.
*   **One `receipt`**: `{room_id, message_id, user_id, delivered_at, read_at}`, used in `message.receipts` and `receipt.delivered`. **`watermark`**: `{room_id, user_id, last_read_sequence}`, used in the join reply's `read_watermarks` (an array, not a map keyed by user id) and in `receipt.read`.
*   `read_state`: `{room_id, message_id, read, read_at, unread_count, last_read_sequence, high_water_sequence}`. `report`: the current payload without `content_type` and `audit_metadata`. `user`: `{user_id, subject, display_name, avatar_url}`. `device`: without `last_applied_sync_sequence`, with `delivered_room_sequences: [{room_id, sequence}]`.
*   `inserted_at` becomes `created_at` in every public object and event; the Ecto columns keep their names.
*   Every field is always present; "no value" is `null` (section 8).
*   **Timestamps**. `Narada.Timestamp.encode/1` (in the domain, because stored ledger payloads need it too) renders every timestamp as RFC 3339 UTC with six fractional digits and `Z`: bodies, replies, events, jsonb payloads, `policy.send_until`, the socket ticket and token `expires_at` and room presence `online_at` (integer seconds today). `encode/1` pads any precision to microseconds.
*   Ledger payload builders stay in the domain (`EventType`); a spec test validates them against the same component schemas as the JSON modules.

**Host user ids.** `room_members` gains `subject` (`text`, not null), copied from `users.subject` like `display_name` and `avatar_url`; a user's subject never changes, so the copy cannot go stale. `build_create_members/1` and `add_new_member/3` put `subject` into the member attrs from the user they load (`add_new_member/3` returns `:user_not_found` when it is nil); `create_room/3` and `add_membership_epoch/3` pass the attrs to `insert_member!/2`, and the not-null column refuses a map without it. `plan_members/2` reads `member.subject` instead of joining `users`. `MemberJSON.admin_member/1` reads `member.subject`, so `Payload.room_admin/1` drops its `Accounts.users_by_ids/1` lookup. `subject` is required in every member object and `membership.*` payload from v0.1.0. `GET /api/v1/users` covers users who are no longer members.

### 6. Operator settings and discovery

Parsed by new functions in `Narada.Config`, called from `config/runtime.exs` in all environments, stored under `config :narada, :uploads, max_bytes:, allowed_types:` and `config :narada, Narada.RateLimit, limits: %{send:, reaction:, upload:, typing:}`. `Narada.Limits` reads them per call with `Application.get_env/3` and today's defaults, so feature tests change a setting with `Application.put_env/3` (restored in `on_exit`). Test modules that call `Application.put_env/3` use `async: false`. Boot stops with an error naming the variable when a value is invalid.

| Variable | Valid values | Default | Effect |
|---|---|---|---|
| `NARADA_UPLOAD_MAX_BYTES` | integer 1 to 5368709120 (the single presigned PUT limit) | `26214400` | Upload size cap, checked in `Narada.Media` only; both database CHECKs become `size_bytes > 0`. |
| `NARADA_UPLOAD_ALLOWED_TYPES` | `*` alone, or comma-separated `type/subtype` (trimmed, lower-cased; no wildcards or parameters) | the built-in list | Allowed upload content types. |
| `NARADA_RATE_LIMIT_SEND`, `_REACTION`, `_UPLOAD`, `_TYPING` | integer 0 to 10000; `0` turns that limit off | `40`, `60`, `20`, `60` | Per user, per minute, per node. |

Built-in upload list: `image/jpeg, image/png, image/webp, image/gif, image/heic, image/heif, video/mp4, video/quicktime, video/webm, audio/mp4, audio/mpeg, audio/aac, audio/ogg, audio/webm, audio/wav, application/pdf, text/plain, application/zip` and the three OOXML types (`…wordprocessingml.document`, `…spreadsheetml.sheet`, `…presentationml.presentation`). `audio/m4a` is dropped; clients send `audio/mp4`. With any list, a declared content type must match `^[a-z0-9][a-z0-9!#$&^_.+-]{0,63}/[a-z0-9][a-z0-9!#$&^_.+-]{0,63}$` or the upload is `file_type_not_allowed`. `Storage.content_disposition/2` serves `inline` only for `image/jpeg, image/png, image/webp, image/gif, image/heic, image/heif` and every `video/*` and `audio/*` type; everything else, including `image/svg+xml`, is `attachment`. `@max_members` stays the constant 100 and `Narada.Limits.max_room_members/0` returns it; the `DOS.BinToAtom` sobelow comments still hold because the cap cannot exceed 100.

**Discovery**. `GET /api/v1/server`, behind `AuthPlug` (clients always hold a JWT first, and it keeps `server_version` from anonymous fingerprinting), returns:

```json
{"data": {"api_version": 1, "protocol_versions": [1], "feature_level": 1, "server_version": "0.1.0",
  "limits": {"upload_max_bytes": 26214400, "upload_allowed_types": ["image/jpeg", "..."],
    "message_body_max": 10000, "message_custom_max_bytes": 16384, "http_body_max_bytes": 1000000,
    "max_room_members": 100, "history_limit_max": 100, "socket_max_frame_bytes": 262144,
    "socket_max_channels": 100, "rate_limits": {"send": 40, "reaction": 60, "upload": 20, "typing": 60}}}}
```

`limits` also reports `presence_query_max_user_ids`, the bound of the presence `query` event. `upload_allowed_types` is `["*"]` when any type is allowed; a rate limit of `0` means off. `server_version` is `to_string(Application.spec(:narada, :vsn))`. `docs/changelog.md` has one entry per feature level, starting at 1 for v0.1.0. A test asserts that the reported socket limits equal the endpoint configuration.

### 7. Documentation and contract tests

*   **Two specs**: `docs/openapi.yaml` for `/api/v1`, `docs/openapi-admin.yaml` for `/admin/v1`, so a client SDK never ships admin operations. Spec rules:
    *   `openapi: 3.1.0` (Swift OpenAPI Generator supports 3.0.3 and 3.1.0, not 3.2; [supported features](https://raw.githubusercontent.com/apple/swift-openapi-generator/main/Sources/swift-openapi-generator/Documentation.docc/Articles/Supported-OpenAPI-features.md)).
    *   Nullable fields as type arrays (`type: [integer, "null"]`), listed in `required`. `format: uuid`, `date-time` (with a `pattern` for the six-digit `Z` form) and `int64`.
    *   One `Error` and one `ErrorDetails` schema; shared `components/responses`.
    *   Only the subset common to JSON Schema Draft 07 and 2020-12 (no `prefixItems`, no `unevaluatedProperties`).
    *   A unique camelCase verbNoun `operationId` per operation (`listInbox`, `getRoom`, `updateMyRoomPreferences`, `sendMessage`, `getSync`, `getServerInfo` …) and one tag per resource.
    *   Open response enums as `anyOf: [{enum: [...]}, {type: string}]`; request enums closed. `RoomEvent` as `anyOf: [{oneOf: [$ref per type], discriminator: {propertyName: type, mapping}}, {type: object}]`, the generator's documented open-union pattern ([useful patterns](https://raw.githubusercontent.com/apple/swift-openapi-generator/main/Sources/swift-openapi-generator/Documentation.docc/Articles/Useful-OpenAPI-patterns.md)).
    *   Every Phoenix event payload, join reply and channel reply is a named schema in `components/schemas` of `openapi.yaml`; `realtime.md` links to them.
*   **Spec validation in tests**. Test-only dependencies `{:jsv, "~> 0.28.0", only: :test}` (locked at 0.28.0) and `{:yaml_elixir, "~> 2.12", only: [:dev, :test]}` (already locked at 2.13.0 through `mix_audit`; the matching `only:` avoids a diverged-dependency error). `NaradaWeb.SpecAssertions` loads each YAML once, builds it with `JSV.build_init!(formats: true)` and `JSV.build_add!/2`, builds one key per component with `JSV.build_key!(ctx, JSV.Ref.parse!("#/components/schemas/<Name>", :root))`, keeps the root in `:persistent_term`, and exposes `assert_schema(value, name)` (`JSV.validate(value, root, key: key)`) and `assert_response(conn, status, name)`. Controller and channel tests validate bodies, replies and pushes; `ChannelCase.wire/1` (`Jason.encode!` then `Jason.decode!`) makes channel tests assert string keys, as clients see them. Oaskit is not used: it validates controller operations, and channel payloads need named components without an operation.
*   **Coverage tests.** `openapi_coverage_test.exs` parses both YAML files, maps Phoenix `:param` to `{param}`, takes `Phoenix.Router.routes(NaradaWeb.Router)` filtered to `/api/v1` and `/admin/v1` (excluding HEAD), and fails on any method-and-path pair present on one side only, on a duplicate `operationId`, and on an operation without one. `realtime_doc_test.exs` compares `NaradaWeb.Realtime.server_events/0` and `client_events/0` with the event tables of `realtime.md`, and `EventType.all/0` with its `## Room event types` table (type and payload field names).
*   **Lint.** A `docs` CI job (`actions/setup-node`, repository root) runs `npx --yes @redocly/cli@2.87.0 lint` on both specs. 1.x is the archived `v1-archive` line ([npm](https://www.npmjs.com/package/@redocly/cli)).
*   **`docs/protocol/realtime.md`**, complete enough for a hand-written Phoenix client: the URL `<socket_url>/websocket?vsn=2.0.0`; V2 frames `[join_ref, ref, topic, event, payload]`; `phx_join`, `phx_reply {status, response}`, `phx_error`, `phx_close`; the heartbeat `[null, ref, "phoenix", "heartbeat", {}]` every 30 s against the 60 s server timeout; reconnect with exponential backoff and jitter; the ticket in `Sec-WebSocket-Protocol` as `base64url.bearer.phx.<base64url(ticket)>` beside `phoenix`; always fetch a fresh ticket before reconnecting (phoenix.js 1.8.17 accepts an `authToken` function); the connect-failure flow; frame and channel caps; topics; the transport matrix; client and server event tables with payload schema links and a Recovery column; join replies and terminal join errors; the ordering, gap and replay rules; the inbox version rule; sync paging and `full_resync`; idempotency semantics; room event types; and the visibility of `subject` and `external_key` to co-members; server-initiated close: the server closes the socket on suspension or revocation without a reason frame; the client fetches a fresh ticket, and that call returns `account_suspended` or `device_revoked`.
*   **`docs/host-integration.md`**: the user JWT for hosts: algorithms per mode (HS256, OIDC); required `sub` (subject rules) and `exp`; optional `nbf` and `iat` (checked with leeway); `iss`/`aud` when configured; `name` and `picture` update `display_name`/`avatar_url` when valid and different, and are copied to memberships per section 5; one user issuer per deployment. An open socket is not closed when its JWT expires; a new socket ticket needs a valid JWT. Suspending a user or revoking a device closes its sockets.
*   **`docs/protocol/errors.md`**: the generated catalog table, the unknown-code rule and the unparsable-body rule. **`docs/client-quickstart.md`**: CUJ 1 with curl and a short JavaScript socket example, using the same requests as `smoke.sh`. **README**: a Client API section linking the documents; the section 6 variables; a note that `external_key` and `subject` are visible to room members, so hosts should use opaque values; `mix ecto.reset` after pulling (first written in PR 5).

### 8. Compatibility policy and wire rules (from v0.1.0)

This section also governs `/admin/v1` and `docs/openapi-admin.yaml`; a breaking admin change needs `/admin/v2`.

**Wire rules**.

*   Keys are snake_case, and a field name has one type and meaning within each object type.
*   Ids are lowercase UUID strings and opaque: no version checks, no time derived from them, no ordering by them.
*   Integers are at most 2^53−1. Order comes from `sequence` (or `version` for room objects), never from timestamps.
*   Responses, replies and events are required-plus-nullable: every documented field is present, "no value" is `null`, no key is conditional. Event payload fields added later are filled on read by `EventType.render/2`.
*   Requests are optional and never nullable: a missing field means the default, `null` is `invalid_request`. Body fields must already have their JSON types; query parameters are parsed strings.
*   Every response enum is open and every request enum closed. Open: `room.event.type`, `inbox.updated.reason`, `inbox.removed.reason`, `removals[].reason`, `message.type`, `member.role`, `room.kind`, `membership.left.cause`, presence `status`, `intent` and `activity`, `device.platform`, `error.code`, `fields[].code`, and the keys of `policy.permissions`. An unknown `inbox.updated.reason` means "replace the row"; an unknown `message.type` renders as unsupported, using `body` if present; an unknown `room.event` type advances the cursor; an unknown error `code` is handled by `status`.
*   Timestamps are RFC 3339 UTC with six fractional digits and `Z`.

**Non-breaking, allowed in v1:** new routes, new optional request fields, new response fields, new event types, new values of open enums, new error codes (only for a condition that could not occur before or that returned `internal`), new keys in `details` or in the error object, new reply fields. Clients must ignore unknown fields, event names, `details` keys and codes.

**Breaking, needs `/api/v2` or `protocol_version: 2`:** removing or renaming a route, field, event, error code or channel input; changing a status code or a field's type; making an optional request field required; changing a field's nullability; changing an enum between open and closed; renaming an `operationId` or component schema; making an unpaginated list paginated; lowering a protocol ceiling; changing a stored ledger payload other than additively. A future protocol 2 is served on a new socket path; `/socket` stays protocol 1.

**Limits.** Protocol ceilings are fixed in code and frozen: `socket_max_frame_bytes`, `socket_max_channels`, `http_body_max_bytes`, `message_body_max`, `message_custom_max_bytes` and the `limit` maximums. Deployment limits (`upload_max_bytes`, `upload_allowed_types`, `max_room_members`, `presence_query_max_user_ids`, `rate_limits`) are whatever `GET /api/v1/server` reports. Clients read them and never hardcode them, and an operator changing one is not a contract change.

**Stable and diagnostic.** `error.code`, `status`, each code's client action and the keys of `details` are stable; changing a code's status or client action is breaking. `error.message`, `details.reason` and `fields[].message` are diagnostics clients must not branch on.

**Deprecation inside v1**. A deprecated route, field, event or code is marked `deprecated: true` in the spec and recorded in `docs/changelog.md` under its feature level. It stays until `/api/v2`. `Deprecation` ([RFC 9745](https://www.rfc-editor.org/rfc/rfc9745.html)) and `Sunset` headers are added with the first real deprecation. From v0.1.0, `/api/v1` stability is independent of the server's semver. Every contract change is recorded under its feature level.

## Non-Functional Requirements

*   **Security.** Non-members cannot tell a missing room from someone else's. Request bodies are JSON only and at most 1 MB; socket frames at most 256 KiB; at most 100 channels per socket. The presence device comes from the ticket. No per-user state goes to a shared room topic. `audit_metadata` leaves the reporter's response. Catalog messages are fixed strings. Active content is never served inline. Boot stops on invalid settings. `server_version` is visible only to authenticated users.
*   **Performance.** Inbox versions add one batched `user_sync_states` read per fan-out. Removing alias broadcasts and `unread.updated` cuts per-change broadcasts. Spec validation runs only in tests.
*   **Compatibility.** Breaking by design before v0.1.0; section 8 after.
*   **Migrations.** No production deployment exists, so the baseline migrations are edited in place (`room_members.subject`, the two size CHECKs, dropping `devices.last_applied_sync_sequence`). From v0.1.0, migrations are append-only.

## Risks & Mitigations

| Risk | Category | Impact | Mitigation |
|---|---|---|---|
| Inbox fan-out is O(members²) per send | Scalability | A larger cap makes sends slow and payloads large | Cap stays at most 100; raising it is a separate design |
| `subject` and `external_key` are visible to co-members | Privacy | Host data exposed to other users | Documented in README and `realtime.md`: use opaque values |
| `NARADA_UPLOAD_ALLOWED_TYPES=*` accepts any declared type | Security | Stored script content on the storage origin | Content-type syntax check; explicit inline list excludes SVG |
| An unmapped domain reason becomes a 500 | Failure | Client mistakes surface as server errors | Totality test on the reason table; regex scan of reason literals (`{:error, :atom}`, `{:error, {:atom, _}}`, `Repo.rollback(:atom)`, `\|\| :atom`) with the allow-list as backstop; new code returns named reasons through `Repo.transact/2` and `with` |
| Live events reorder or repeat in a cluster | Correctness | An SDK drops an event or loops on false gaps | Gap rule with a 500 ms buffer; replay cursor reaches high water; test with 6 before 5 |
| The presence duplication is inferred from source, not observed | Correctness | The fix may be unneeded or incomplete | The two-node `:peer` test in PR 8 fails before the change and passes after |
| JSV 0.x API or `$ref` resolution changes | Tooling | Spec validation breaks on upgrade | Test-only, locked version, one helper module; the first PR that uses it (PR 3) builds every component key |
| Fingerprint bytes change (a refactor, a JSON library swap) | Correctness | Retries become false `operation_conflict` | Golden-vector tests on `Ledger.fingerprint/1` |
| The frame cap is too small for some encoder | Compatibility | A legal message closes the socket | Cap derived from the worst-case escaped size with about 16% headroom over full escaping; raising later is non-breaking |
| Rate limits are counted per node | Failure | In a cluster the effective limit is N times the setting | Documented next to the variables and in `GET /api/v1/server` docs |
| Eleven stacked PRs | Complexity | A late PR forces rebases of earlier ones | Merge in order; each PR passes the full CI on its own |
| `client_operations` grows without bound | Scalability | Table growth | Pruning job after 30 days, deferred |
| Editing baseline migrations | Failure | Existing development databases no longer match | README tells developers to run `mix ecto.reset` (PR 5) |

## Alternatives Considered

### Alternative A: Keep the old routes as aliases for one release

*   **Reason for Rejection**: No client uses them; aliases double the spec, tests and SDKs.

### Alternative B: Generate OpenAPI from controller annotations (`open_api_spex`)

*   **Pros**: The spec sits next to the code; it offers `assert_operation_response`.
*   **Reason for Rejection**: It targets OpenAPI 3.0 (its root defaults to `openapi: "3.0.0"`, [changelog](https://open-api-spex.hexdocs.pm/changelog.html)) while the SDK generators need 3.1 type arrays, and it adds a runtime dependency and annotations on every action. Response drift is caught instead by validating test responses against the hand-written spec (section 7).

### Alternative C: Look up `subject` from `users` on every read

*   **Reason for Rejection**: An extra preload wherever members load, including inside ledger transactions; `room_members` already copies profile fields and `subject` never changes.

### Alternative D: Keep integer codes on client routes

*   **Reason for Rejection**: Two vocabularies for the same conditions; one catalog lets an SDK share error handling.

### Alternative E: Let the socket accept `external_key` too

*   **Reason for Rejection**: Two ways to name a room everywhere; clients get UUIDs from room objects, and the admin API keeps key addressing.

### Alternative F: Keep host-locked messages (an admin-only `locked` flag)

*   **Reason for Rejection**: A new column, flag and code for an unstated need; a host posts an immutable statement as a system message.

### Alternative G: Settings in the database through the admin API

*   **Reason for Rejection**: A table, routes, caching and cross-node invalidation; limits change rarely, and a restart is acceptable.

### Alternative H: Keep `membership.revoked`

*   **Reason for Rejection**: `cause` on `membership.left` carries the same information with one event type.

### Alternative I: Append a sync entry for every co-member on every read

*   **Reason for Rejection**: O(members) writes and pushes per read, to keep `members[].last_read_sequence` current in room objects.

### Further rejected options

| Option | Reason for rejection | Source |
|---|---|---|
| RFC 9457 `application/problem+json` | Channels need the same object, where `type` URIs and HTTP-only `status` semantics mean nothing; Stripe, Google AIP-193, Microsoft Graph and Matrix use custom envelopes | [RFC 9457](https://www.rfc-editor.org/rfc/rfc9457.html), [AIP-193](https://google.aip.dev/193), `standards.md` §1 |
| `Idempotency-Key` header | Channels have no headers; body ids give both transports one mechanism. Its semantics are adopted (section 3) | [IETF draft-09](https://www.ietf.org/archive/id/draft-ietf-httpapi-idempotency-key-header-09.html) |
| `operation_conflict` as 409 | The IETF draft uses 422 for a key reused with a different payload and keeps 409 for an in-flight duplicate, which Narada never has. Stripe uses 409, so this is a judgment call (owner decision 8) | IETF draft §2.7 |
| `If-Match`/412 for revisions | 412 is defined for header conditions; RFC 9110 uses a version conflict as its 409 example; channels cannot send headers | [RFC 9110 §15.5.10](https://www.rfc-editor.org/rfc/rfc9110.html#section-15.5.10) |
| RFC 8288 `Link` paging | Not readable by browsers without CORS exposure; cursors are sequence numbers the client stores | `standards.md` §5 |
| Date-based API versions | Suit one hosted deployment; self-hosted servers need discovery, not pinning | [Stripe versioning](https://docs.stripe.com/api/versioning) |
| `x-should-retry` header | A Stainless convention; channels have no headers. The catalog's client action and `status` serve instead | `sdk.md` §2 |
| `request_id` in the error body | Would make HTTP and channel error objects differ; `x-request-id` is exposed through CORS instead | brief conflict 13 |
| Splode, or a compile-time reason macro | A flat catalog needs neither; one table plus a totality test covers it (the macro may come later) | [Splode](https://splode.hexdocs.pm/Splode.html) |
| Hammer for rate limits | The in-house ETS fixed window is equivalent on one node; Hammer's cluster mode is only eventually consistent | [Hammer](https://hammer.hexdocs.pm/readme.html) |
| Discord, Ably or Socket.IO style session resume | Needs server-side session buffers and still needs a full-resync path; the durable ledger and sync log already provide recovery | [Socket.IO recovery](https://socket.io/docs/v4/connection-state-recovery/) |
| Item-less `inbox.updated` pokes | Two shapes under one event name break typed decoders (kotlinx fails on missing fields); `inbox.removed` is a separate event | [kotlinx config](https://kotlinlang.org/docs/serialization-json-configuration.html) |
| Integer `sync_sequence` on inbox pushes with gap arithmetic | Sync sequences are not consecutive per pushed item, so gaps would be false; an integer blocks later computed positions. `version` is compare-only | brief conflict 6 |
| Stripe's `object` field and `expand`; epoch-millisecond timestamps | Solve problems Narada does not have; `GET /users` covers lookups; Swift and Kotlin parse RFC 3339 | `sdk.md` §5 |
| Oaskit for spec validation | Works on controller operations; channel payloads need named components. Plain JSV does both | [Oaskit external specs](https://oaskit.hexdocs.pm/external-specs.html) |
| Unauthenticated discovery endpoint | Clients always hold a JWT first; auth keeps `server_version` from fingerprinting | brief conflict 12 |

## Decisions for the owner

Each item is decided as shown; the owner can overrule any single one.

1.  **Clients see `external_key`**: yes, documented as visible to members.
2.  **Clients may send `silent` messages**: yes, with no Policy permission needed.
3.  **Uploads**: default cap 25 MiB, the built-in list above, `*` allowed with the inline safeguard.
4.  **`subject` is visible to co-members**: yes, documented; no switch.
5.  **Decided: the member cap is fixed at 100 and reported in `GET /api/v1/server`; a lower operator cap can be added later without a wire change**, because the contract needs only the cap to be discoverable and no user asks to lower it.
6.  **Host-locked messages are dropped** (Alternative F).
7.  **Every success body is wrapped in `data`**, including `GET /sync` (paging fields beside it).
8.  **Decided: `operation_conflict` is 422**, because it is a "fix the request" error and the IETF draft reserves 409 for an in-flight duplicate, which Narada never has.
9.  **Decided: `client_message_id` is required on client sends**, because every retry path depends on it and making it required after v0.1.0 would be breaking. Admin sends already require it.
10. **Decided: idempotency ids are remembered for at least 30 days**, because an offline phone may retry after days and the sync log uses the same window.
11. **Decided: the error object carries `status`**, because channel replies have no HTTP status and SDKs need a fallback for unknown codes.
12. **Decided: `unread.updated` is removed**, because it leaks one member's unread count to the room and duplicates `inbox.updated`.
13. **Decided: departures and hides are `inbox.removed {id, reason, version}`**, because one schema per event name is what typed decoders need.
14. **Decided: room objects carry a compare-only `version`**, because pushes from different processes can arrive reversed and leave a stale unread count.
15. **Decided: the sync cursor is fully opaque, with one reset code (`sync_cursor_expired`) for every unusable cursor**, because a secret rotation must not look like a client bug, and an opaque cursor lets the server later drop the per-member sync writes.
16. **Decided: `high_water_sequence` always means the ledger high water; the inbox's old value is `last_message_sequence`**, because one name with two meanings makes clients miss edits and reactions.
17. **Decided: `GET /api/v1/server` exists from v0.1.0, behind auth**, because limits differ per deployment and SDKs would otherwise carry "endpoint missing" logic forever.
18. **Decided: request bodies are JSON only, at most 1 MB**, because form parsing is why `"true"` is accepted today and tightening later is breaking.
19. **Decided: the socket accepts only the V2 serializer, frames up to 256 KiB and 100 channels per socket**, because a second wire format and unbounded frames would be frozen otherwise.
20. **Decided: `body` is counted in code points (at most 10,000) and `custom` is at most 16,384 bytes**, because the frame cap needs a byte bound and grapheme counting gives none.
21. **Decided: one `room` shape for inbox, sync, pushes and `GET /rooms/:room_id`, one `member` and one `receipt` shape, and `created_at` instead of `inserted_at`**, because each extra shape is an extra SDK type and renames are free only now.
22. **Decided: message events omit `reactions` and `receipts`, and reaction events drop `op`**, because an edit payload with `reactions: []` wipes reactions in clients.
23. **Decided: other members' read positions come only from `read_watermarks` and `receipt.read`, not from `members[]`**, because a read would otherwise need a sync entry and push for every co-member; the cost is that an inbox row cannot show "seen" for a direct room without joining it.
24. **Decided: protocol ceilings are frozen, deployment limits are whatever `GET /api/v1/server` reports, and a deprecated item stays until `/api/v2`**, because operators must be able to tune limits without a contract change and removal inside v1 contradicted the breaking-change rule.
25. **Decided: `GET /users` returns any user who shared a room with the caller in any membership epoch, with no overlap requirement**, because a client must be able to render the sender of any old message it still holds.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

Eleven stacked pull requests, merged in order. Each passes the full CI on its own (Verification Plan), and no test in a PR depends on a later PR. From PR 3 on, each PR updates the `components/schemas` of the shapes it changes and validates them in its tests. All paths are from the repository root; `lib/` and `test/` mean `server/lib/` and `server/test/`.

### PR 1: one error catalog and error object

*   `lib/narada_web/controllers/error_codes.ex` (modify): catalog records (status, message, client action, meaning) for the section 2 codes, the existing and admin codes, and Phoenix-level `not_found`, `not_acceptable`, `payload_too_large`; new `unauthorized` ("Missing, invalid or expired credentials.") and `member_limit` ("The room has reached its member limit.") messages; the `@reasons` table and generated `from_reason/1`; `to_json/0`; remove the moduledoc sentence about integer codes.
*   `lib/mix/tasks/narada.gen.errors.ex` (create): writes the `errors.md` table and `errors.json`; it replaces the text between `<!-- codes:start -->` and `<!-- codes:end -->` in `errors.md` and writes `errors.json`, both under `Path.expand("../docs/protocol", File.cwd!())` when run from `server/`.
*   `lib/narada_web/controllers/error_json.ex` (modify): `error/2` builds `{code, message, status, details}`; `render/2` per section 2 (including `Ecto.Query.CastError`'s 400); remove the generated template comments.
*   `lib/narada_web/controllers/fallback_controller.ex` (modify): every reason through `from_reason/1`; `details.fields` as `[{field, code, message, limit}]` from `traverse_errors/2` metadata; log `internal`.
*   `room_controller.ex`, `attachment_controller.ex`, `device_controller.ex`, `report_controller.ex`, `socket_ticket_controller.ex`, `group_controller.ex`, `sync_controller.ex` in `lib/narada_web/controllers/` (modify): `action_fallback`, return `{:error, reason}`; delete `RoomController.error/2,3`, `floor_error/3`, `high_water_error/2`, `mutation_error/2`; `DeviceController.error/3`, `changeset_error/2`; `AttachmentController.error/2`, `error_status/1` (and its test at `attachment_controller_test.exs:210`); `SocketTicketController.forbidden/1`; `GroupController`'s integer-code replies. `SyncController` drops `requires_full_resync` and the embedded `resync` snapshot.
*   `lib/narada_web/plugs/auth_plug.ex`, `plugs/rate_limit.ex`, `lib/narada/rate_limit.ex` (modify): render with `ErrorJSON.error/2`; token reasons become `unauthorized`; `:auth_not_configured` becomes 503 `auth_unavailable`; `Narada.RateLimit.retry_after/0` feeds `Retry-After` and `details.retry_after`. Windows and `retry_after/0` use `Integer.floor_div/2` and `Integer.mod/2`; `retry_after = max(1, ceil((60_000 - mod(now_ms, 60_000)) / 1000))`.
*   `lib/narada_web/plugs/admin_auth.ex` and `test/narada_web/plugs/admin_auth_test.exs` (modify): render with `ErrorJSON.error/2`; `ErrorJSON.envelope/2` is deleted. `test/narada_web/controllers/fallback_controller_test.exs` (modify): `operation_conflict` 422, and the "exactly the admin catalog" test checks the catalog against `errors.json`. `README.md` line 81: 422 `operation_conflict`.
*   `lib/narada_web/channels/room_channel.ex`, `presence_channel.ex`, `inbox_channel.ex` (modify): replies and join errors through `from_reason/1` and `ErrorJSON.error/2`; malformed topics and non-members per section 2.
*   `lib/narada/policy.ex` (modify): `:not_member`, `:room_frozen`, `:send_window_closed`, `:edit_window_closed`/`:delete_window_closed`.
*   Reason inventory: re-run it over `lib/` at `9bba510` and list any further literals before merging.
*   `lib/narada/chat.ex` (modify): distinct not-found reasons (`mutation_context/3`, `preference_context/3`, `remove_member/3` and the rest); `:not_member` in `send_message/3`, `mutation_context/3`, `preference_context/3`, `mark_read/3`, `mark_delivered/3`, `hide_message/3`, `search_messages_v1`, `remove_member/3`; `:target_not_member`; `mark_read/3`/`mark_delivered/3` return `:message_not_found` for another room or an invisible message and cast `message_id` first, and `remove_member/3` casts `room_id` first (no `Ecto.Query.CastError`); renames `:message_deleted`, `:system_message`, `:reserved_type`; `{:member_limit, max_members()}`.
*   `lib/narada/ledger.ex` (modify): `history/3`, `replay/4`, `join_metadata/2` return `:not_member` or `:room_not_found`; `inspect_operation/6` returns `:room_not_found`.
*   `Storage` adapters and `lib/narada/ledger/event_dispatcher.ex` (modify): `:not_found` is renamed `:object_missing`, so a leaked internal atom cannot render as a client `not_found`.
*   `lib/narada/attachments.ex` (modify): `:upload_invalid_state` for upload sessions only (`deletion_payload/1` and `confirm_deletion_locked/1` keep `:invalid_state`); named reasons in every `attach/4` `else` clause; distinct not-found reasons; `:not_member`. `lib/narada/attachments/deletion_worker.ex` (modify): match `:attachment_not_found`.
*   `lib/narada/devices.ex` (`:device_not_found` in `revoke_current/2`, `checkpoint/3`, `mark_room_delivered/4`), `accounts.ex` (`set_status/2` returns `:user_not_found`), `presence.ex` (`{:version_conflict, intent, version}`), `media.ex` (`:file_type_not_allowed`, `{:file_too_large, max}`) (modify).
*   `lib/narada/sync.ex` (modify): `decode_cursor/2` and `fetch/3` return `{:error, :sync_cursor_expired}` for every unusable string cursor (expired, below floor, above high water, bad signature, another user's) and `:invalid_cursor` only for a non-string.
*   `test/support/channel_case.ex` (modify): `wire/1`.
*   `docs/protocol/errors.md`, `docs/protocol/errors.json` (create, generated).
*   `server/scripts/smoke.sh` (modify): assert `.error.code` strings (`upload_incomplete`, `account_suspended`, `stale_revision` with `.error.details.current_revision`), `.error.status`, and `.error.details.floor_sequence` at line 168.
*   Tests:
    *   `test/narada_web/error_catalog_test.exs` (create): `errors.md` and `errors.json` equal the generator output; reason-table totality; the regex scan with the allow-list; one request per status (400, 401, 403, 404, 409, 422, 429, 503) asserting `{code, message, status, details}`; Phoenix 404, a parse error and 406; CUJ 2 over HTTP and `message:send` (same `code`, `message`, `status`, `details`); non-member read, send and member removal return `room_not_found`; non-member target returns `user_not_found`; a non-member removing a user who is not a member gets `room_not_found`; another-room receipt returns `message_not_found`; `:auth_not_configured` returns 503; attachment ownership cases and attach with a malformed `operation_id`; stale presence intent returns `version_conflict` details; `details.fields` for a 10,001-character admin message body is `[{field: "body", code: "too_long", limit: 10000, …}]`.
    *   Regression tests for the two `Ecto.Query.CastError` paths: a non-UUID or numeric body `message_id` on read is `message_not_found`; a non-UUID room in member removal is `room_not_found`.
    *   `test/narada_web/controllers/sync_device_controller_test.exs` (modify): an expired, tampered, foreign and above-high-water cursor each return 409 `sync_cursor_expired` with empty `details`.
    *   Existing controller, channel and domain tests (`test/narada_web/controllers/*`, `channels/*`, `plugs/rate_limit_test.exs`, `test/narada/{policy,chat,attachments,ledger,media,accounts,presence}_test.exs`) (modify): string codes, `status`, the 429 shape, renamed reasons; channel error assertions go through `wire/1`.

### PR 2: HTTP edge

*   `lib/narada_web/endpoint.ex` (modify): `Plug.Parsers, parsers: [:json], length: 1_000_000, json_decoder: Phoenix.json_library()` with no `pass`; remove `Plug.MethodOverride` and `Plug.Session`.
*   `lib/narada_web/endpoint.ex` exposes `def session_options, do: @session_options`; `lib/narada_web/router.ex` (modify): the `/dev` scope pipes through a `:dev_browser` pipeline with `plug Plug.Session, NaradaWeb.Endpoint.session_options()`, `:fetch_session` and `:protect_from_forgery`.
*   `lib/narada_web.ex` (modify): `use Phoenix.Controller, formats: [:json]`.
*   `lib/narada_web/controllers/error_codes.ex`, `error_json.ex` (modify): `unsupported_media_type` (415, `fix_request`); `Retry-After: 5` on 503 codes. Regenerate `errors.md`/`errors.json`.
*   `lib/narada_web/plugs/cors.ex` (modify): `access-control-expose-headers: retry-after, x-request-id`.
*   Tests: a form-encoded body is 415 `unsupported_media_type`; a body over 1,000,000 bytes is 413 `payload_too_large`; a JSON `POST` with body `{"_method":"DELETE"}` to a DELETE-only path returns 404 `not_found`; a 503 carries `Retry-After`; CORS responses expose both headers (`test/narada_web/plugs/cors_test.exs`). The PR description records a manual check that `/dev/dashboard` renders with `dev_routes`.

### PR 3: wire shapes and spec components

*   `lib/narada/timestamp.ex` (create): `encode/1`.
*   `lib/narada_web/controllers/` (create): `message_json.ex`, `member_json.ex`, `room_json.ex`, `room_event_json.ex`, `receipt_json.ex`, `device_json.ex`, `attachment_json.ex`, `report_json.ex`, `presence_json.ex`; each with `@type t`.
*   `lib/narada/chat.ex` (modify): delete `message_json/1`, `inbox_json/1`, `inbox_member_payload/1`, `receipts_json/1`, `receipt_payload/1` as wire builders; `attach_visible_activity/1` rows (`%{room, membership, visible_last_message, visible_unread_count}`) are the data `RoomJSON.room/1` takes, in `broadcast_inbox_for_room/2`, `broadcast_inbox_update/3` and `Sync.room_heads/2`; the `receipt.read` broadcast carries a watermark; `Chat` and `Sync.fetch/3` return structs and rows, not wire maps, and `SyncController` renders them; the inbox fan-out calls `RoomJSON.room/1` until PR 7 moves it into `NaradaWeb.Realtime`.
*   `lib/narada/ledger.ex` (modify): delete `event_json/1`; `join_metadata/2` returns data; `read_watermarks` is a list.
*   `lib/narada/chat.ex` (modify, in addition to the bullet above): stored `message.created`/`message.edited` payloads are built by a private domain function `Chat.message_payload/1` (today's map, string keys) until PR 7 replaces it with `EventType` builders.
*   `lib/narada/ledger/event_dispatcher.ex` (modify): `publish/1` renders with `NaradaWeb.RoomEventJSON.event/1`.
*   `lib/narada_web/controllers/room_controller.ex`, `device_controller.ex`, `attachment_controller.ex`, `report_controller.ex`, `sync_controller.ex`, `admin/*` (modify): `render/3` with the JSON modules; delete `room_json/2`, `device_json/1`, `attachment_json`, `report_json`; `GET /api/rooms/:id` returns `room`; `PUT /devices/current` returns 200 on create and update; the report omits `content_type` and `audit_metadata`.
*   `lib/narada_web/controllers/admin/payload.ex` (modify): `MemberJSON.admin_member(member, subject)` (arity 2) replaces `Payload.member/2`; PR 9 changes it to `admin_member/1` reading `member.subject`.
*   `lib/narada_web/channels/room_channel.ex`, `presence_channel.ex` (modify): replies through the JSON modules; `message:delete` replies with the message and `receipt:read` with `read_state`.
*   `lib/narada_web/controllers/socket_ticket_controller.ex`, `admin/token_controller.ex`, `admin/payload.ex` (modify): `expires_at`, `send_until` and `created_at` (renamed from `room_admin.inserted_at`) through `Narada.Timestamp.encode/1`.
*   `docs/openapi.yaml` (create): `openapi: 3.1.0`, `info`, empty `paths`, and `components/schemas` for `Error`, `ErrorDetails`, `Message`, `Member`, `Room`, `Receipt`, `Watermark`, `ReadState`, `Device`, `Attachment`, `Report`, `RoomJoinReply`, `RoomEvent` (envelope only; payload variants come in PR 7).
*   `server/mix.exs`, `mix.lock` (modify): `jsv` and `yaml_elixir` per section 7.
*   `test/support/spec_assertions.ex` (create); `test/support/conn_case.ex`, `channel_case.ex` (modify): import it.
*   `server/scripts/smoke.sh` (modify): expect 200 at lines 96 and 99.
*   Tests: `test/narada_web/spec_assertions_test.exs` (create): every component key builds, and a known-bad value fails; every shape has a validated example in its controller or channel test; channel replies equal HTTP `data` for send, edit, delete, reaction set and read; `read_watermarks` is an array; no public body contains `inserted_at`, and every timestamp matches the six-digit `Z` pattern (including socket ticket and admin token `expires_at`), except inside `room.event` payloads (`/events` `data[].payload` and live `room.event`); PR 7 adds both checks for stored payloads; `GET /api/rooms/:id` and `GET /api/inbox` items validate against the same `Room` schema; `PUT /devices/current` returns 200 twice; the report omits moderator fields.

### PR 4: one route prefix, UUID-only rooms, user lookup

*   `lib/narada_web/params.ex` (create): section 3 API.
*   `lib/narada_web/router.ex` (modify): section 1 table and parameter names; delete the `/api` scope.
*   `lib/narada/chat.ex` (modify): `get_room/1` casts; delete `resolve_room/1` and `list_archived/1`; `list_inbox(user_id, opts \\ [])` with `archived: false` default; `preference_context/3` uses `get_room/1`; new `update_member_preferences/3` and `list_related_users/2` (`Repo.transact/2` and `with`).
*   `lib/narada_web/controllers/room_controller.ex` (modify): every action reads `"room_id"`/`"message_id"` and uses `get_room/1`; `inbox` with `?archived` through `Params`; delete `archived/2`; `update_me` replaces `mute` and `archive`; `hide` as POST; `read` parses `message_id` with the path rule; history accepts only `*_sequence` cursors.
*   `lib/narada_web/controllers/attachment_controller.ex` (modify): `allocate` reads `"room_id"`, `complete` `"upload_id"`, `download`/`delete` `"attachment_id"`.
*   `group_controller.ex` (delete); `member_controller.ex`, `user_controller.ex`, `user_json.ex` (create); `report_controller.ex` (modify route); `admin/member_controller.ex`, `admin/message_controller.ex` (modify): `fetch_room/1` drops its own cast.
*   `lib/narada/presence.ex` (modify): `cast_user_ids/2` public.
*   `docs/openapi.yaml` (modify): `User`, `MemberPreferences`.
*   Tests: route table lists only `/api/v1`, `/admin/v1`, `/health` and `/dev` with `dev_routes`; a malformed id per path parameter returns its `*_not_found`; an `external_key` in any client room path (including hide and `PATCH /me`) is `room_not_found`; each moved route returns the section 1 status and validates against its schema; member removal returns 204; `PATCH /me` (both fields with one `inbox.updated` reason `archive.updated`, empty body, `"true"`, unknown key `invalid_preferences`, one action not permitted changes nothing); `?archived=maybe` is `invalid_filter`; a malformed search `around_message_id` is `message_not_found`; history with `before` is `invalid_cursor`; `GET /users` (former co-member, a user who joined a group after another member left can look that member up, system user, unrelated omitted, duplicates removed, missing `ids` and 101 ids are `invalid_user_ids`); `test/narada/chat_test.exs` (modify: delete the `resolve_room` test, `list_archived` calls become `list_inbox(u, archived: true)`); the nine test files that call `/api/...` paths (`admin_token_controller_test`, `admin_user_controller_test`, `auth_conn_test`, `non_uuid_subject_test`, `policy_status_test`, `report_controller_test`, `room_controller_test`, `plugs/force_ssl_test`, `plugs/rate_limit_test`) (modify).

### PR 5: paging and sync

*   `lib/narada/ledger.ex` (modify): history sets only the cursor of its direction (after mode never null); `replay/4` sets `next_after_sequence` per section 1 when `has_more` is false.
*   `lib/narada/sync.ex` (modify): body without `high_water_sequence`/`floor_sequence`; `changed_rooms/1` returns `[%{id, reason}]` from the entry type (`membership.left` → `left`, `room.hidden` → `hidden`).
*   `lib/narada_web/controllers/room_controller.ex` (modify): every cursor, `generation` and `limit` query parameter parses through `Params`; delete `history_options/1`, `cursor_alias/3`, `optional_integer/2`, `required_integer/2` and `parse_nonnegative_integer/1`.
*   `lib/narada_web/controllers/sync_controller.ex`, `room_controller.ex` (modify): sync body per section 1; inbox adds `has_more: false, next_cursor: null`; every `limit` through `Params` (`invalid_limit`); the sync limit no longer falls back silently to 100.
*   `lib/narada_web/controllers/room_json.ex` (modify): `high_water_sequence` (ledger) and `last_message_sequence`.
*   `lib/narada/devices.ex`, `devices/device.ex`, `device_json.ex`, `device_controller.ex` (modify): drop `last_applied_sync_sequence`; `delivered_room_sequences` as `[{room_id, sequence}]` (stored map unchanged); `checkpoint/3` parses with `Params` and uses `Repo.transact/2`.
*   `server/priv/repo/migrations/20261201000006_create_devices.exs` (modify): drop the column and its CHECK.
*   `README.md` (modify): run `mix ecto.reset`, or `docker compose down -v`, after pulling.
*   `docs/openapi.yaml` (modify): `SyncPage`, `Removal`, `HistoryPage`, `EventsPage`, `InboxPage`, `DeviceCheckpoint`, `Room` fields.
*   `server/scripts/smoke.sh` (modify): step 5 drops the `.high_water_sequence` comparison and asserts that the cursor page's `.next_cursor` differs from the first page's and that `.data.rooms | map(.id) | index($ROOM)` is non-null; device bodies read `.data.delivered_room_sequences`.
*   Tests: replay where the newest events are hidden returns `next_after_sequence == high water` and `has_more: false`; a history after-page whose remaining messages are all hidden returns `has_more: false` and `next_after_sequence` equal to high water; replay with more pages keeps the last returned sequence; history paging per mode (before: `next_before_sequence` null iff `has_more` false; after: `next_after_sequence` never null; around: both null); non-integer `limit` is `invalid_limit` on history, events, search and sync; the sync body has exactly `data`, `full_resync`, `next_cursor`, `has_more`; leave gives `removals: [{id, reason: "left"}]` and hide `hidden`; a client that pages a `full_resync` until `has_more` is false sees every room (one page in v0.1); room `high_water_sequence` equals the join reply's after a reaction while `last_message_sequence` does not change; checkpoint with the array form; inbox has `has_more: false`.

### PR 6: message rules

*   `lib/narada/chat/message_params.ex` (create): `Narada.Chat.MessageParams.{Send, Edit, Delete, Reaction}` with `@type t` and `fingerprint_input/1`.
*   `lib/narada_web/message_params.ex` (create): section 3 API on `NaradaWeb.Params`.
*   `lib/narada_web/controllers/room_controller.ex`, `lib/narada_web/channels/room_channel.ex` (modify): send, edit, delete and `reaction:set` parse with `MessageParams`; delete the channel's `optional_revision_and_operation/1`, `required_string/2`, `required_uuid/2` and the controller's `required_revision/1`, `required_uuid/2`; a channel `message_id/1` helper returns `:message_not_found` for a missing or malformed id, used by `message:*`, `reaction:set` and `receipt:*`.
*   `lib/narada/chat.ex` (modify): structs in `send_message/3`, `edit_message/6`, `delete_message/5`, `set_reaction/6`, `send_server_message/3` and `message_multi/6` with `@spec`; fingerprint from `fingerprint_input/1`; remove the string-key fallbacks and the `stringify_keys/1` calls in the listed message functions only; section 3 check order; `system_message?/1`; `check_public_message_attrs/1` allows `silent`; `edit_message/6` on `Repo.transact/2`; delete `edit_message/4` and `delete_message/3`.
*   `lib/narada/chat/message.ex` (modify): `count: :codepoints`; `validate_custom_size/1` (16,384 bytes; it adds the error with `validation: :length, kind: :max, count: 16_384`); `body_max/0`, `custom_max_bytes/0`.
*   `lib/narada_web/controllers/admin/message_controller.ex` (modify): builds `%MessageParams.Send{}`.
*   `lib/narada/attachments.ex` (modify): write only `custom.attachment_ids`; `request_user_deletion/2` follows the section 3 delete order (membership, attachment exists, system message, ownership as `attachment_not_found`, already deleted, policy) and the renamed reasons.
*   `README.md` Admin API section (modify): an admin-posted member message is editable by that member.
*   Tests:
    *   Silent client send: accepted, no unread increment, no push, no un-hide, editable by its sender. `silent: "false"` is `invalid_silent`; client `type: "system"` is `reserved_type`; editing a system message is `system_message`; an admin-posted member message is editable by that member.
    *   Check order: a non-owner editing a deleted message gets `forbidden`; editing a deleted message in a frozen room gets `message_deleted`; replaying a delete or an edit after a freeze returns the first result.
    *   Same malformed send, edit, delete and reaction give the same `code` and `details.reason` on both transports; a channel edit without `operation_id` and an HTTP `expected_revision: "3"` are `invalid_request`; a send without `client_message_id` is `invalid_operation_id` on both.
    *   Idempotency: a resend with the same `client_message_id` returns 201, the same `id` and no second `room.event`; `{"body":"x"}` then `{"body":"x","silent":false}` replays; a changed body is 422 `operation_conflict`; two concurrent identical sends (two tasks, shared sandbox) return one message; a send that failed validation can be retried with the same id.
    *   Golden vectors: `Ledger.fingerprint(fingerprint_input(%Send{…}))` and the edit, delete and reaction equivalents equal fixed hex strings, independent of key order; adding a defaulted field to a struct leaves the v0.1.0 vectors unchanged.
    *   Bounds: a body of 10,000 emoji code points is accepted and of 10,001 is `validation_failed` (`too_long`, `limit: 10000`) on both transports; `custom` of 16,385 bytes is `validation_failed` (`too_long`, `limit: 16384`), also on the admin API.
    *   A malformed `message_id` returns `message_not_found` on HTTP read and each channel event that takes one; `attachments_test.exs` asserts only `attachment_ids`; tests of the deleted functions move to `edit_message/6` and `delete_message/5`.
    *   Deleting an attachment of a system message is `system_message`, and after the delete window closes it is `delete_window_closed`.

### PR 7: room events

*   `lib/narada/ledger/event_type.ex` (create): the 12 types, payload builders, `all/0`, `render/2`.
*   The `membership.left` sync entry is `%{"removed" => true, "generation" => g, "cause" => c}`; the host `reason` is stored only in the ledger payload.
*   `lib/narada/chat/room_event.ex` (modify): `validate_inclusion(:type, EventType.all())`.
*   `lib/narada/chat.ex`, `lib/narada/attachments.ex` (modify): every event insert through `EventType` builders; message payloads without `reactions`/`receipts`; reaction payloads without `op`; one `end_membership/4` (`Repo.transact/2`) for leave, admin removal and host removal; delete the `membership.revoked` insert, the `member.added`/`member.removed` and `unread.updated` broadcasts, `toggle_reaction/4` and `Chat.broadcast/3`; receipts and the inbox fan-out through `NaradaWeb.Realtime`; PR 7 creates `inbox_updated/3` emitting today's payload (the room object plus `reason`), and `server_events/0` lists `room.event`, `typing`, `receipt.read`, `receipt.delivered`, `inbox.updated`. PR 8 changes `inbox_updated/3` to `{reason, message_id, room}` and adds `inbox_removed/3` and `presence_updated/2` (with `presence.updated` in `server_events/0`). `redact_earlier_events!/2` writes `redacted: true`. `membership.updated` is written only when `role` changes; a `send_blocked`-only change writes no ledger event.
*   `lib/narada_web/realtime.ex` (create): the section 4 API except `inbox_removed/3` and `presence_updated/2`, with `inbox_updated/3` in today's shape as described above.
*   `lib/narada/ledger/event_dispatcher.ex` (modify): delete `legacy_event/1`, `@legacy_keys`, `legacy_payload/1`; publish through `Realtime.room_event/2`.
*   `lib/narada_web/channels/room_channel.ex` (modify): subscribe before `Ledger.join_metadata/2` and unsubscribe if the join fails; typing through `Realtime.typing/3` with `room_id`; close after its user's `membership.left`; delete `reaction:toggle`; catch-all `handle_in/3`; room presence `online_at` as a timestamp string.
*   `lib/narada_web/controllers/room_event_json.ex` (modify): payload through `EventType.render/2`.
*   `docs/openapi.yaml` (modify): one payload schema per event type and the open `RoomEvent` union; `TypingEvent`, `ReceiptDelivered`, `ReceiptRead`.
*   `README.md` Admin API section (modify): member removal writes `membership.left` with `cause: "removed_by_host"`.
*   Tests:
    *   Only `room.event` arrives for ledger changes (`room_channel_test.exs`, `ledger_test.exs`); every `Realtime` payload encodes with Jason and has `room_id` on room topics; every stored payload of each type validates against its schema, before and after redaction (`redacted: true`).
    *   An edit event carries no `reactions` key; a reaction event carries no `op`; `RoomEvent.changeset/2` refuses an unknown type.
    *   `membership.left` `(cause, reason, actor_id)` for leave, room-admin removal, host removal with and without a reason; the sync entry's `cause`; `admin_member_controller_test.exs`, `chat_test.exs` and `admin_room_controller_test.exs` (modify) assert `membership.left` and the absence of `member.added`/`member.removed`.
    *   A removed member's channel closes; others stay open. `reaction:toggle` and an unknown event are `invalid_request` (`unknown_event`).
    *   `Realtime.room_event/2` for sequence 6 then 5 pushes both, in arrival order and unchanged; an event committed during a join is pushed or at or below the reply's `high_water_sequence`.
    *   No `unread.updated` is pushed after a read; `receipt.read` carries a watermark.
    *   Tests of `toggle_reaction/4` move to `set_reaction/6`.
    *   Setting `send_blocked` alone appends no `room_events` row; a role change writes `membership.updated` with `changed: ["role"]` and `room_id`.

### PR 8: inbox, presence and socket limits

*   `lib/narada/chat.ex`, `lib/narada/sync.ex` (modify): inbox reasons per the section 4 table; `inbox.updated` as `{reason, message_id, room}`; `inbox.removed` for leave/removal (departed member) and hide; `Sync.versions/1`; `version` in `/inbox`, `/sync` and pushes; `removals[]` entries carry `version`; `full_snapshot` leaves out memberships with `hidden_at`; `changed_rooms/1` returns a hidden membership's room in `removals` with `hidden`; the fan-out skips hidden memberships; the `message.hidden` sync payload stores `message_id`.
*   `lib/narada_web/realtime.ex`, `room_json.ex` (modify): `inbox_updated/3`, `inbox_removed/3`, `version`.
*   `lib/narada_web/channels/presence_channel.ex` (modify): no `device_id` or `watch` join keys; track `socket.assigns.device_id`; presence events parse with `Params`; catch-all.
*   `lib/narada/presence/dispatcher.ex` (modify): `Endpoint.local_broadcast/3` through `Realtime.presence_updated/2`; `viewer_ids` and `status` options.
*   `lib/narada_web/endpoint.ex`, `channels/user_socket.ex` (modify): serializer, `max_frame_size: 262_144`, `max_channels_per_transport: 100`.
*   `docs/openapi.yaml` (modify): `InboxUpdated`, `InboxRemoved`, `PresenceUpdated`, presence replies, `Room.version`.
*   `server/scripts/smoke.sh` (modify): join `inbox:<user_id>` using `.data.user_id` from Bob's `POST /api/v1/socket-ticket` response and wait for `inbox.updated`; a connect with `vsn=1.0.0` is refused; a 300,000-byte frame closes the socket.
*   `.github/workflows/ci.yml` (modify): the test job also runs `elixir --sname ci -S mix test --only cluster`.
*   `test/test_helper.exs` (modify): `ExUnit.start(assert_receive_timeout: 5_000, exclude: [:cluster])`, so plain `mix test` skips the `:peer` test. CI runs it only through `elixir --sname ci -S mix test --only cluster`.
*   Tests:
    *   Each inbox reason in the section 4 table arrives at the right recipients (`inbox_channel_test.exs`); the departed member gets exactly `inbox.removed {id, reason: "left", version}`; hide gives `inbox.removed` `hidden`; `message.hidden` carries `message_id`.
    *   Versions: two pushes for one user increase; a push built before a `/sync` snapshot has `version <=` the snapshot's; two pushes for the same room delivered in reverse order leave the newer room; an `inbox.updated` built before a leave and delivered after `inbox.removed` is ignored.
    *   Hidden rooms: after hide, a silent message, an edit and a reaction in that room give the hider no `inbox.updated`, and `/sync` (cursor and full) returns the room only in `removals` with `hidden`; a non-silent message brings it back in `rooms`.
    *   Presence join ignores a supplied `device_id` and tracks the ticket's device; `watch` is ignored.
    *   `test/narada/presence_cluster_test.exs` (`@tag :cluster`): each `:peer` node starts `Phoenix.PubSub`, `NaradaWeb.Endpoint` with `server: false`, `NaradaWeb.Presence` and the dispatcher with stub `viewer_ids` and `status`; one track yields exactly one `presence.updated` per subscriber.
    *   Endpoint configuration test: `/socket` lists only the V2 serializer and `max_frame_size: 262_144`; `UserSocket` has `max_channels_per_transport: 100`.

### PR 9: subject in member data

*   `server/priv/repo/migrations/20261201000002_create_rooms_and_members.exs` (modify): `room_members.subject` (`text`, not null).
*   `lib/narada/chat/room_member.ex` (modify): field and changeset.
*   `lib/narada/chat.ex` (modify): section 5 host user id changes; `member` payload builders in `EventType` include `subject`.
*   `lib/narada_web/controllers/member_json.ex` (modify): `subject`; `admin_member/1` reads `member.subject`; `admin/payload.ex` `room_admin/1` drops `Accounts.users_by_ids/1`.
*   `test/support/fixtures.ex`, `test/support/test_token.ex` (modify): users get `subject: "sub-" <> id`; `TestToken.sign/2` signs the user's subject; `room_fixture/2` passes each member's subject.
*   `docs/openapi.yaml`, `docs/openapi-admin.yaml` (modify `Member`; the admin file is created here with `AdminMember` only and completed in PR 11).
*   Tests: room, inbox, `membership.joined` payloads and admin member responses carry `subject` and validate; adding a member with no user row is `user_not_found`; tests that call `ensure_member` or `Chat.create_room/3` with random ids create the users first. The PR description repeats the `mix ecto.reset` note.

### PR 10: operator settings and discovery

*   `lib/narada/config.ex` (modify): `upload_max_bytes!/1`, `upload_allowed_types!/1`, `rate_limit!/2`, each raising with the variable name.
*   `server/config/runtime.exs` (modify): call them in all environments.
*   `lib/narada/limits.ex` (create): getters with defaults plus the constants `max_room_members/0` (100), `presence_query_max_user_ids/0`, `message_body_max/0`, `message_custom_max_bytes/0`, `http_body_max_bytes/0`, `history_limit_max/0`, `socket_max_frame_bytes/0`, `socket_max_channels/0`.
*   `lib/narada/media.ex`, `attachments/upload_session.ex`, `attachments/attachment.ex`, `storage.ex`, `rate_limit.ex` (modify): limits from `Limits`; content-type syntax check; explicit inline list; `0` turns a limit off.
*   `server/priv/repo/migrations/20261201000007_create_attachments.exs` (modify): both CHECKs become `size_bytes > 0`.
*   `lib/narada_web/controllers/server_controller.ex`, `server_json.ex` (create); `router.ex` (modify): `GET /api/v1/server`.
*   `docs/changelog.md` (create): feature level 1. `docs/openapi.yaml` (modify): `ServerInfo`.
*   `server/scripts/ci/prod-config-check.sh` (modify): boot with every new variable set to a valid non-default value, then check that `NARADA_UPLOAD_MAX_BYTES=abc` stops boot. README configuration table (modify).
*   Tests (`test/narada/config_test.exs` for parsing; feature tests with `Application.put_env/3`): a lowered size cap gives `file_too_large` with `details.max_bytes`; CUJ 4 (cap 104857600 accepts a 26 MiB session and attachment, refuses 200 MiB, `5368709121` fails to parse); a custom list refuses other types, `*` accepts `application/x-custom`, a malformed type is refused, SVG is `attachment`; send limit `0` never limits; one invalid-value test per variable; `GET /api/v1/server` validates against `ServerInfo`, reflects `put_env` changes, reports `["*"]` for any type, and its socket limits equal the endpoint configuration.

### PR 11: spec paths and protocol docs

*   `docs/openapi.yaml` (modify): every `/api/v1` path with `operationId`, tag, request and response schemas and the error codes each can return. `docs/openapi-admin.yaml` (modify): every `/admin/v1` path.
*   `docs/protocol/realtime.md`, `docs/client-quickstart.md`, `docs/host-integration.md` (create).
*   `test/narada_web/openapi_coverage_test.exs`, `test/narada_web/realtime_doc_test.exs` (create): section 7 rules.
*   `test/narada_web/controllers/*_test.exs` (modify): `assert_response/3` on each route's success and error responses, so every documented response is exercised.
*   `.github/workflows/ci.yml` (modify): the `docs` lint job.
*   `redocly.yaml` (create) at the repository root: `extends: [recommended]`, with both specs declaring a `bearerAuth` HTTP bearer security scheme, `servers: [{url: /}]` and a `summary` per operation.
*   `README.md` (modify): the section 7 README items; the "pre-0.1, APIs may change" notice on line 7 now says that from v0.1.0 `/api/v1` and `/admin/v1` follow the section 8 policy.

### Verification Plan

**Per PR**, the jobs in `.github/workflows/ci.yml`:

*   lint: `mix deps.get --check-locked`, `mix check.static` (`compile --warnings-as-errors`, format, unused deps, sobelow, audit);
*   test: `mix test`, then `mix ecto.rollback --all && mix ecto.migrate`, on PostgreSQL 15 and 17; from PR 8 also `elixir --sname ci -S mix test --only cluster`;
*   prod-config: `server/scripts/ci/prod-config-check.sh`;
*   smoke: the two `docker compose -f compose.yaml -f compose.smoke.yaml` commands;
*   secrets: gitleaks v8.30.1 and `scripts/check-hygiene`;
*   from PR 11: the `docs` job.

If GitHub Actions cannot run, run the same commands on the maintainer's Linux runner and put the commit SHA and result in the PR description.

**Goals and CUJs to tests:**

| Goal or CUJ | Test or step | PR |
|---|---|---|
| Goal 1 | route table; malformed path id per parameter; `external_key` paths; 415 and 413 | 2, 4 |
| Goal 2, CUJ 2 | `error_catalog_test.exs` (generated docs, totality, scan, envelope per status, HTTP vs channel `room_frozen`); `fields` shape; `CastError` regressions | 1 |
| Goal 3 | only `room.event` for ledger changes; payload schemas per type and after redaction; `Realtime` payloads encode; `RoomEvent` type inclusion | 7 |
| Goal 4 | silent send; `reserved_type`; system immutability; required `client_message_id`; body and `custom` bounds; `attachment_ids` | 6 |
| Goal 5 | same code and `details.reason` on both transports; check order; idempotency, concurrency and golden vectors; channel reply equals HTTP `data` | 3, 6 |
| Goal 6 | `membership.left` triples and sync entry; `inbox.removed` for the departed member | 7, 8 |
| Goal 7, CUJ 3 | member payloads carry `subject`; `GET /users` returns a former co-member | 4, 9 |
| Goal 8, CUJ 4 | config parsing; raised and lowered upload caps; `*` and SVG; rate limit `0`; `GET /api/v1/server` | 10 |
| Goal 9, CUJ 5 | replay cursor reaches high water; out-of-order pushes; join race; removals with reasons; inbox versions; `full_resync` paging; `sync_cursor_expired` for every bad cursor | 1, 5, 7, 8 |
| Goal 10 | spec component validation (from PR 3); OpenAPI and realtime coverage; catalog docs; Redocly lint | 1, 3, 11 |
| CUJ 1 | `smoke.sh` follows the quickstart: string codes (PR 1), 200 device registration (PR 3), inbox join and `inbox.updated`, `vsn` and frame checks (PR 8); `client-quickstart.md` uses the same requests (PR 11) | 1, 3, 8, 11 |

### Verification notes (checked while writing this design)

*   **`custom` had no size bound.** `Narada.Chat.Message.changeset/2` casts `custom` as `:map` with no validation; `check_public_message_attrs/1` and `Admin.MessageController` only check `is_map/1`. `body` uses `validate_length(:body, max: 10_000)`, which counts graphemes by default, so its byte size was unbounded too. Section 3 adds both byte bounds; the frame cap depends on them.
*   **JSV can validate against components of a hand-written OpenAPI document.** JSV 0.28.3 docs: `build_key!/2` accepts `JSV.Ref.parse!("#/some/path", :root)`, and `validate/3`'s `:key` option "is useful when validating with a JSON document that contains schemas but is not itself a schema"; `:default_meta` defaults to Draft 2020-12, so no `$schema` is needed. Oaskit 0.18.0 loads external specs and offers `Oaskit.Test.valid_response/3` but documents only controller operations and ships no YAML parser, so plain JSV was chosen. Versions on hex.pm: jsv 0.28.0 (2026-11-19) is locked because 0.28.2 changed regex classes for OTP 28 and Narada runs OTP 27.3; yaml_elixir 2.13.0 is already in `mix.lock`. Not yet run: building the whole YAML; PR 3's first test does that.
*   **`max_channels_per_transport` is unverified.** Before PR 8, confirm that `Phoenix.Socket` 1.8.17 supports `max_channels_per_transport`; if it does not, PR 8 names the enforcement point (a join counter in `UserSocket`) before merging.
*   **Phoenix 1.8.17 delivers presence diffs per node.** `lib/phoenix/presence.ex` at v1.8.17 (no local `deps/`, read from GitHub) sends each computed diff with `Phoenix.PubSub.local_broadcast(state.pubsub_server, topic, broadcast, state.dispatcher)`, and the tracker hands every node the diffs replicated from other nodes. Narada's dispatcher re-broadcasts each local diff with `Endpoint.broadcast/3`, and intent events arrive on every node through `PubSub.broadcast/3`, so each notice is sent once per node. The duplication itself is still inferred; PR 8's two-node test confirms it.

--------------------------------------------------------------------------------
