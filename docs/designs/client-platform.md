# Narada client platform: SDK, UI kits, demo app and server stage 0

*   **Author:** Narada maintainers
*   **Status:** Draft
*   **Date:** 2026-12-06

--------------------------------------------------------------------------------

## Overview

Narada is a self-hosted messaging server. Its client contract is published at feature level 1: `/api/v1` over HTTP plus a Phoenix Channels socket, protocol version 1. Today every app that uses Narada has to implement that contract itself.

This programme gives app developers:

*   a TypeScript SDK that implements the contract;
*   React hooks on top of it;
*   two ready-made UI kits, one for Expo/React Native and one for the web;
*   a demo messaging app (inbox, rooms, media, later calls) laid out like Signal, that exercises all of it.

Before the SDK's first release, a server track ("stage 0a") adds the contract pieces the SDK needs for correct offline behaviour. A second server track ("stage 0b") runs alongside the SDK. It adds a load harness, performance targets, rate limits on every route, fuzzing and a threat model.

The work ships in stages. Each stage ends with a release that app developers or server operators can use:

| Stage | Delivers | Gated by |
|---|---|---|
| 0a | Server contract additions: send with attachments, hide route and hides in sync, paged first sync, `features` on `/server` | nothing |
| 0b | Server telemetry, load harness and performance targets, rate limits on every route and socket event, fuzzing, threat model, ASVS level 2 checklist | nothing; runs alongside stage 1 |
| 1 | Core SDK, runtime adapters (web, Expo/React Native, NitroUI), hooks, two UI kits, demo app, demo host backend | 0a |
| 2a | Push, end to end. Server side: device push fields, per-device delivery, APNs, FCM and Expo adapters. SDK and kits: token registration, opening the right room from a notification. Ends with a credentialed run on an iOS simulator, an Android emulator and an Expo dev build | 1, and 0b's telemetry, harness, rate limits and threat model |
| 2b | Voice notes, media gallery, link previews | 2a |
| 3 | Search across rooms, disappearing messages | 2b |
| 4 | Voice and video calls through LiveKit, in an optional package | 3 |

This document covers the whole programme at the level of architecture and contracts. Its file-level implementation plan covers stages 0a and 0b only. Stage 1, stage 2a (including its server push track) and later stages each get their own design document.

### Terms

*   **Host:** the app developer's own backend. It signs users in, mints Narada JWTs and manages rooms through the admin API.
*   **NitroUI:** a native UI runtime ([margelo/nitro-ui](https://github.com/margelo/nitro-ui)) with its own React renderer and module environment (`nitro-core`, "bare" modules). It is separate from React Native, so React Native packages do not run on it. `nitro-networking` is its HTTP and WebSocket module.
*   **Expo dev build:** an Expo app built with its own native code, as opposed to Expo Go, which cannot load custom native modules.
*   **phoenix.js:** the JavaScript client for Phoenix Channels, which the server's socket speaks.
*   **Sync high water:** the newest entry in a user's sync log (`user_sync_events`). A sync cursor points at a position in that log.
*   **Presence intent:** a user's chosen availability (`intent:set`), for example `dnd`.
*   **Hole:** a range of a room's history between two cached ranges that the device has not fetched.
*   **Leader tab:** on the web, the one browser tab that holds the socket and runs the outbox.
*   **Codec boundary:** the single place in the SDK where message text is encoded and decoded, so encryption can be added later.
*   **Dexie:** a small IndexedDB wrapper. **Web Locks** and **BroadcastChannel** are browser APIs for cross-tab locks and messages.
*   **ASVS:** the OWASP Application Security Verification Standard, version 4.0.3.
*   **LiveKit:** an open-source WebRTC media server, used for calls in stage 4.

Paths in this document are relative to `/api/v1` unless they start with `/admin/v1`.

## The Problem

**Implementing the contract by hand is hard to get right.** A client has to:

*   fetch a short-lived socket ticket and pass it in the WebSocket subprotocol header;
*   join room, inbox and presence topics, and rejoin after every reconnect;
*   detect gaps in each room's `sequence` numbers and replay the missing events before showing newer ones;
*   page `/sync` with its opaque cursor and apply `removals`;
*   give every send a `client_message_id` so retries don't create duplicates;
*   map each error `code` to the action the error catalog prescribes (retry, back off, sign in again, resync, refetch, give up).

A mistake in any step makes a client lose messages, show them twice, or show them out of order. Two contract bugs (a stale `version` on `inbox.removed`, and a `socket_url` with an `http` scheme) were caught only in code review, because no client used the contract yet.

**Apps that people use daily need offline behaviour.** People expect a messaging app to open without waiting for the network, show their recent conversations offline, accept messages while offline and send them later. That needs a local store, an outbox and a sync engine. Today each app would build those itself.

**The maintainers build apps on NitroUI as well as Expo and the web.** NitroUI has its own renderer and module environment, so React Native packages do not run on it, and it has no transactional store. Without an adapter, NitroUI apps get nothing from the SDK.

**The server has gaps that block a correct client:**

*   Sending a message with attachments takes three calls (allocate, upload, attach). Other members briefly see the message without its files, and a crash between calls leaves a message that never gets its files.
*   `/sync` does not report messages the user hid, so a second device keeps showing them.
*   The first full sync returns everything in one response and ignores `limit`, so it grows without bound for large accounts.
*   `GET /server` reports a contract `feature_level` but not what one deployment has switched on. A client cannot tell "this server has no object storage" from a broken request.

**The server's performance has not been measured.** The repository has no load test or benchmark. There is no baseline for messages per second, delivery latency, first-sync time or memory per connection.

**The server sends no push notifications.** The push worker and its filters (muted rooms, already read, silent messages) exist, but the only adapter does nothing. Its design also isn't ready for real providers: it queues one job per recipient rather than per device, it doesn't record which provider a token belongs to, and it cannot tell a dead token from a temporary failure. This is fixed in stage 2a, together with push in the SDK.

## Goals

Each goal names the stage that must meet it.

1.  **[1] Short integration.** A React app on the web or on Expo shows a user's inbox and a working chat room with no more than 30 lines of app code, not counting the host's own token endpoint. App code never handles tickets, sequences, cursors or revisions.
2.  **[1] Correct under bad networks.** These named checks pass in the SDK's CI against a real server:
    *   a message sent while offline is delivered exactly once after reconnecting;
    *   a forced resync (server answers `resync`) recovers without losing or duplicating messages;
    *   a gap in a room's sequence is detected and replayed before newer events are shown;
    *   a message hidden on device A while device B's sync cursor expires is not shown on B after B resyncs;
    *   on the web, the outbox moves to a new leader tab when the leader tab closes;
    *   on the web, a write queued in a follower tab survives the leader tab crashing during the handoff;
    *   upgrading the SDK keeps every queued outbox entry.
3.  **[1] Offline first.** On a cold start, the inbox and each room's most recent messages render from the local store before any network response. Sends made offline show as pending, then sent or failed with a retry action.
4.  **[1] Three runtimes.** The core and hooks run on the web, Expo/React Native (dev builds) and NitroUI. The web and Expo/React Native get ready-made UI kits; NitroUI gets the core, its adapter and the hooks.
5.  **[1] Safe across server versions.** The SDK states the lowest `feature_level` it supports (4). Below it, the client refuses to start with `server_too_old`. A feature the server lacks or has switched off returns `not_supported` naming the feature, instead of a raw `not_found` (see "Server version check").
6.  **[0b] Measured server performance**, from a load harness that lives in the server repository. The server runs on a 4 vCPU, 8 GB machine with Postgres on the same machine:
    *   25,000 connected users, each holding inbox, presence and one room channel;
    *   1,000 sends per second sustained, under the load profile below;
    *   send to receive under 50 ms at the median and under 150 ms at the 99th percentile, in the same region, at that load;
    *   server memory (RSS) under 4 GB at 25,000 connections;
    *   the complete first sync of an account with 1,000 rooms, all pages, in under 2 seconds.

    **Load profile.**

    | Setting | Value |
    |---|---|
    | Send transport | HTTP `POST /rooms/{room_id}/messages`, as the SDK sends |
    | Room mix | 70 % direct chats, 30 % groups of 3–20 members; the mix is recorded in each report |
    | Receipts | each recipient sends a delivered receipt per message, and a read receipt every 10 seconds per active room |
    | Typing | one event every 10 seconds per active sender |
    | Push | off (push arrives in stage 2a and gets its own run) |
    | Server settings | `NARADA_ADMIN_TOKEN_MINT=true` in hs256 mode; the send limit raised for harness users |

    **Targets are fixed.** The numbers above don't move with the baseline. Stage 0b is done when Groups 5 to 9 are merged. The first full harness report (Group 6b) follows once the load machines exist (see Open Questions). A target that report misses is recorded at the measured number with a tracking issue, and performance fixes continue as ongoing work that gates nothing.
7.  **[0b] Security bar:**
    *   a written threat model;
    *   the OWASP ASVS 4.0.3 level 2 checklist completed;
    *   fuzzing in CI of every request parameter parser and the socket frame decoder;
    *   a rate limit on every route and socket event;
    *   the existing dependency audit kept in CI.
8.  **[2a] Push through APNs, FCM and Expo.** Notifications are delivered per device. CI tests each adapter against a fake provider. An on-demand credentialed run checks real delivery to an iOS simulator, an Android emulator and an Expo dev build.
9.  **[4] Calls behind a switch.** Calls are off unless an operator configures them. `GET /server` reports them in `features` only when they are available, and the SDK and kits hide call controls otherwise.

## Non-Goals

*   **End-to-end encryption.** Message text passes through the SDK's codec boundary so encryption can be added later, but nothing is encrypted now.
*   **Swift and Kotlin SDKs.** TypeScript only.
*   **Client-created rooms.** Rooms stay under the host's control through the admin API.
*   **A NitroUI UI kit.** NitroUI apps build their own screens on the hooks.
*   **Push to web browsers.**
*   **Expo Go.** The native modules need Expo dev builds.
*   **Full history on the device.** The server keeps full history; the device caches recent messages per room and pages older ones from the server.
*   **The server fetching links.** Link previews are built on the sender's device.
*   **Multi-node performance targets.** Stage 0b targets are for one node. Clustering keeps working but isn't benchmarked in this programme.
*   **Several apps with separate push credentials on one server.** One server has one APNs key, one FCM project and one Expo account (stage 2a).

## Open Questions

*   **NitroUI socket upstream.** Will upstream accept [margelo/nitro-ui#1253](https://github.com/margelo/nitro-ui/pull/1253) (WebSocket subprotocols) and #996 (close codes and reasons)? Until both merge, the client repository carries the patched `nitro-networking`.
*   **NitroUI SQLite module.** Does a C++ SQLite module build and link in NitroUI's `nitro-core` environment on iOS and Android? Existing React Native SQLite modules were ruled out by reading their source, not by building them.
*   **Load test machines.** Who provisions and pays for the two hourly machines (a 4 vCPU, 8 GB server and a load generator, in one region), and on which provider? A machine that runs other services can't be used, because a load test would disturb them. None exist as of 2026-12-06, so Group 6b is deferred until they do. Until then the 50-user `bench` CI job is the only load measurement; it catches a broken load path but is not a baseline and is not compared with the Goal 6 targets.
*   **When is v0.1.0 tagged?** Either before stage 0a merges, so feature levels 2 and up are recorded against a release, or with the SDK's first release. The README's status line changes when the tag is made.
*   **Call ringing (stage 4).** Ringing a locked phone needs PushKit and CallKit on iOS and ConnectionService on Android. Whether Expo push can carry that is unverified; it may need a fourth push path.

## Critical User Journeys (CUJs)

Goals 6 and 7 are checked by the Verification Plan, not by journeys.

### CUJ 1: A developer adds chat to an Expo app

*   **Given**: A host backend that can mint a Narada JWT for its signed-in user, and a Narada server at a known URL.
*   **When**: The developer installs `@narada/react-native`, `@narada/react` and `@narada/ui-native`, wraps the app in the provider with the server URL and a `getToken()` callback, and renders the inbox and room screens from the kit.
*   **Then**: The user sees their rooms, opens one, and sends and receives messages in real time. App code never mentions tickets, sequences, cursors or revisions.

### CUJ 2: Sending on a train with no signal

*   **Given**: A user with the demo app open, a cached room, and no network.
*   **When**: They send three messages, edit the second, and react to a message from someone else. Then the network returns.
*   **Then**: All three messages show as pending immediately. After reconnecting, they are sent in order with the edit already in the second message's body, and the reaction is sent once. Every message is delivered exactly once, and each moves to "sent" or to "failed" with a retry action.

### CUJ 3: Cold start after a week away

*   **Given**: A user who last opened the app seven days ago, with hundreds of new messages across many rooms.
*   **When**: They open the app.
*   **Then**: The cached inbox renders before any network response. The SDK pages `/sync` to bring the inbox up to date, loads the newest page of each room the user opens, and records the gap between the cached messages and that page as a hole, filled only if the user scrolls back into it.

### CUJ 4: A message arrives while the phone is locked (stage 2a)

*   **Given**: A user with the app closed, an iPhone and an Android tablet both registered, and the room not muted.
*   **When**: Someone sends them a message.
*   **Then**: Each device gets one notification with the fixed text "New message" and the room and message ids. Retrying a failed delivery to one device does not notify the other again. A token the provider reports as gone is deleted; a temporary failure is retried.

### CUJ 5: An operator runs a server without calls (stage 4)

*   **Given**: A server with no LiveKit configuration.
*   **When**: An app built with the kit opens a room.
*   **Then**: `GET /server` has no `calls` key in `features`, the kit shows no call buttons, and the SDK's call API returns `not_supported` naming `calls` without making a request.

### CUJ 6: An older self-hosted server

*   **Given**: A server whose `feature_level` is below the SDK's minimum.
*   **When**: The app starts the client.
*   **Then**: The SDK fails at start with `server_too_old` naming both levels, instead of failing later on a missing route.

### CUJ 7: The leader tab closes mid-send

*   **Given**: The web demo open in two tabs; the first tab is the leader. The user types a message in the second tab while offline.
*   **When**: The user closes the first tab, then the network returns.
*   **Then**: The second tab becomes the leader, finds the queued message in the shared store, and sends it once.

### CUJ 8: A NitroUI developer uses the hooks

*   **Given**: A NitroUI app and a host backend.
*   **When**: The developer installs `@narada/nitro` and `@narada/react`, creates the client with the NitroUI adapter, and builds an inbox and a room screen with `useInbox`, `useMessages` and `useSend`.
*   **Then**: The screens show live and cached messages, and offline sends behave as in CUJ 2, with no React Native package installed.

## Technical Plan (Architecture)

### Shape of the system

```text
 Host backend ── mints JWT ──► app (getToken)
      │
      └── admin API (rooms, members, tokens) ──► Narada server
                                                     ▲   │
            HTTP /api/v1 (all writes, sync, history) │   │ socket (room.event,
                                                     │   ▼  inbox, presence, typing)
 ┌──────────────────────────── client app ─────────────────────────────┐
 │  UI kit (@narada/ui-native | @narada/ui-web)  or  NitroUI screens   │
 │                │                                                    │
 │  @narada/react: provider + hooks (no react-native / react-dom)      │
 │                │                                                    │
 │  @narada/core: connection · sync engine · room timelines · outbox   │
 │                codec boundary · inspector · error actions           │
 │                │ runtime adapter interface                          │
 │  @narada/web  |  @narada/react-native  |  @narada/nitro             │
 │  socket, transactional store, leader election (web), push token     │
 └─────────────────────────────────────────────────────────────────────┘
```

### Server, stage 0a: contract additions

Every contract change is additive and lands as its own pull request. A change that adds a route, field or event raises `feature_level` by one, as `docs/changelog.md` requires. Stage 0a ends at feature level 4, which is the SDK's minimum.

#### Send with attachments in one call (level 2)

*   `POST /rooms/{room_id}/messages` and the `message:send` channel event accept an optional `attachments` list of verified upload session ids, at most 10.
*   The server attaches them in the transaction that creates the message. Members never see a message without its files, and a crash leaves either both or neither.
*   **Fingerprint:** the ids join the request fingerprint in client order. They are left out when the list is empty, so requests without attachments keep their current fingerprints. A retry with different ids is an `operation_conflict`.
*   **Order of checks:**
    1.  When the request is parsed: a list longer than 10 gives `invalid_request` with reason `too_many_attachments`; a non-list, a non-UUID value or a duplicate gives `invalid_request` with reason `invalid_upload_ids`.
    2.  The idempotent-resend lookup. A resend returns the original message and checks no sessions.
    3.  Object storage must be configured (`storage_not_configured`).
    4.  Each session must belong to the sender and the room, and be verified and unattached. Any failure gives `upload_invalid_state`, exactly as the attach route does today.
*   **How messages show their files.** Every message object and every `message.created` and `message.edited` event gains `attachments: [{id, content_type, size_bytes, filename, metadata}]`, in client order (stored as a position on each attachment row). This covers HTTP responses, `GET /rooms/{room_id}/history`, `GET /rooms/{room_id}/events` and the live broadcast. `/sync` carries rooms, not messages, and doesn't change.
    *   The field is built from the active attachment rows when the message is read, not stored in event payloads.
    *   A deleted attachment drops out, a deleted or redacted message shows `[]`, and events stored before level 2 gain the field the same way.
    *   A one-call send writes no separate `attachment.attached` event, because `message.created` covers it. `attachment.attached` and `attachment.deleted` stay the events for later changes.
*   **`custom` is untouched.** A one-call send doesn't write `custom.attachment_ids`; the `attachments` field carries the files. The separate attach route stays and keeps its current behaviour.

#### Hidden messages in `/sync`, and an HTTP route to hide (level 3)

*   Today a message can be hidden only through the `message:hide` socket event. A new route `POST /rooms/{room_id}/messages/{message_id}/hide` calls the same function.
*   The route returns 204, is idempotent, and has the same errors as the socket event. The transport matrix in `realtime.md` moves hide from "socket only" to "HTTP and socket".
*   An incremental `/sync` page gains `data.message_hides: [{room_id, message_id}]`, in sync order, built from the `message.hidden` entries already stored in `user_sync_events`. The room is still reported as changed. Hiding a message that is already hidden adds no sync entry, so each message appears once.
*   A second device can then remove the message from its cache. This delivers the `hidden_message_ids` that `client-api-v1.md` deferred, under the name `message_hides`.

#### Paged first sync (no level change)

*   Today a sync without a cursor returns every room in one response and ignores `limit`. A first sync now returns rooms in pages ordered by room id.
*   This is not "an unpaged list made paged" under the README's API stability rule. `SyncPage` is already a paged Log response with `has_more` and `next_cursor` (`openapi.yaml`, `SyncPage`), and `client-api-v1.md` already allows a `full_resync` page with `has_more: true`. A level 1 client that follows `next_cursor` until `has_more` is false receives every room.
*   **Snapshot cursor contract:**
    *   Each snapshot page carries `full_resync: true`, `removals: []` and `message_hides: []`. `has_more` is true on every page but the last.
    *   A snapshot cursor encodes the user's sync high water at the moment the snapshot began plus the last room id returned. It is signed with its own salt, which is how the server tells it from an incremental cursor. It expires after one hour.
    *   Room `version`s are read live on each page. A room changed during paging can appear twice; its `version` makes the second copy safe to apply.
    *   The last page's `next_cursor` is an ordinary incremental cursor from the snapshot's high water, so changes made while the snapshot was being paged arrive on the next incremental call.
    *   An expired, tampered or foreign snapshot cursor, or one whose high water was pruned meanwhile, gives 409 `sync_cursor_expired`, and the client restarts the snapshot.
    *   `limit` keeps today's default (100) and maximum (200).
*   The SDK never calls `/inbox`, which stays unpaged.

#### A `features` object on `GET /server` (level 4)

*   `features` is always present. At level 4 it holds only `attachments.enabled`, which is true when object storage is configured (`Narada.Storage.configured?/0`).
*   Later stages add keys with the routes they describe: `push.providers` in stage 2a, `calls` in stage 4.
*   Clients treat a missing key as "not available". No key ever reports something the server cannot do yet.

### Server, stage 0b: measurement and security

Stage 0b runs alongside stage 1. Its telemetry, harness, rate limits and threat model must be done before stage 2a ships; fuzzing and the ASVS checklist gate nothing beyond 0b itself. Only the rate limits change the contract; they raise `feature_level` to 5.

#### Measurement

*   **Load harness.** A separate Elixir project in the server repository opens real WebSocket connections (Phoenix V2 frames) and makes real HTTP requests. One Elixir process per simulated user keeps 25,000 users on one load machine (see Alternative L).
    *   Each run creates its own users, rooms and tokens through the admin API, ramps up connections, then holds the send rate of the load profile.
    *   It records send-to-receive latency by matching each message's `client_message_id` on the receiving side.
    *   It writes a JSON report (connections held, sends per second, latency percentiles, errors by code, server RSS and CPU, load generator CPU) and a baseline file committed to the repository.
    *   A run counts only if the load generator stayed below 70 % CPU.
*   **Server telemetry** for the two paths the harness can't see from outside: send transaction time, and insert-to-broadcast time per room event. Route and database timings already come from Phoenix and Ecto telemetry.
*   **Runs** use the machines described in Goal 6, with the load generator on a separate machine in the same region.

#### Security

*   A threat model document covering:
    *   the host token, socket tickets, the admin key, uploads, and later push credentials and LiveKit secrets;
    *   assigning per-IP limits for requests that fail authentication to the reverse proxy, documented in a new "Deployment" section of the README.
*   The OWASP ASVS 4.0.3 level 2 checklist, completed, with each item marked met, not applicable, fixed by a merged pull request, or open with a linked issue.
*   Property-based fuzzing in CI of every request parameter parser and the socket frame decoder.
*   Rate limits on every client route and socket event. Today only send, reaction, upload and typing are limited.
    *   The new limits group routes into classes: `read`, `write`, `sync`, `socket_ticket`, `receipt` and `presence`.
    *   The admin API (`/admin/v1`) is exempt: the host backend holding the admin key is trusted, and bulk host jobs and the harness need its full speed. The threat model records this.
    *   Each class is configurable like the current ones and reported in `limits.rate_limits` on `GET /server`.
    *   Defaults are sized from the SDK's worst-case recovery traffic (cold-start sync paging, gap replay, receipts in active groups), so recovery never hits `rate_limited`.

### Server, stage 2a: push delivery

Push moves to stage 2a so its contract is fixed together with the first client that uses it. The stage 2a design document gives the file-level plan. The architecture is set here:

```text
send transaction ──► MessageNotificationWorker (one per recipient; filters: mute, read,
                     silent, deleted, presence intent dnd)
                          │ fans out
                          ▼
                     PushDeliveryWorker (one per device with a token)
                          │ adapter by device.push_provider
                          ▼
           ┌──────────────┼───────────────┐
         APNs            FCM          Expo push ──► ExpoReceiptWorker (scheduled ~15 min later)
           │              │               │                   │
           └──── result: ok | retry(after) | invalid_token | config_error ─────┘
```

*   The recipient job keeps its filters and its uniqueness rule (one job per recipient and message, deduplicated for 24 hours). It then enqueues one delivery job per active device with a token. A retry is per device, so a device that already received the notification is not notified again.
*   The adapter behaviour changes from `ok | error` to four results:
    *   `invalid_token` deletes the token;
    *   `retry` reschedules with the provider's delay;
    *   `config_error` (bad credentials, or a token from the wrong APNs environment) is logged and counted, and leaves the token alone.
*   Bug fix: today a recipient with no stored presence intent is never pushed, because a missing intent counts as "do not send". A missing intent counts as "send"; only `dnd` blocks.
*   Notification text is the fixed text "New message". The payload carries `room_id`, `message_id` and the message `kind`, so a later iOS notification extension can fill in or decrypt the text.

**Requirements the stage 2a design must meet:**

1.  **Idempotent per-device delivery.** Delivering twice for the same message and device never notifies twice, including when the recipient job runs again.
2.  **One active device per token.** Registering a token another device holds moves it; clearing a dead token never removes a newer one.
3.  **The four-result adapter contract** above, for every provider.
4.  **Credentials are deployment settings.** One credential set per provider; nothing per device selects credentials.
5.  **Discovery without exposure.** `features.push.providers` lists the configured providers; no response ever contains a token.

**Input notes for the stage 2a design**, raised in review and not decided here:

*   `push_token` is already an optional, standalone device field, so a token sent without a provider must stay valid.
*   APNs answers `BadDeviceToken` for both a malformed token and one from the wrong environment; telling them apart decides whether the token is deleted.
*   Expo recommends batching sends and polling receipts in batches; receipts can use an Oban job scheduled about 15 minutes out instead of a table.
*   Providers throttle; measure the job volume at the stage 0b send rate in a push-on harness run.
*   Weigh an existing Elixir push library (Pigeon) against hand-written APNs and FCM adapters.
*   SDK logout should revoke the device so a logged-out phone gets no notifications.

### Server, stage 4: calls switch

The operator settings (an on/off switch plus the LiveKit URL, API key and secret), the call-token route, the `calls_unavailable` error and `features.calls` arrive together. Calls are enabled only when the switch is on and all three settings are set.

### Client, stage 1 onward

#### Repository and packages

The client code lives in a separate Apache-2.0 repository, organised as a pnpm workspace:

| Package or app | Contents |
|---|---|
| `@narada/protocol` | Types generated from a pinned copy of `docs/openapi.yaml`, the error catalog and the realtime event schemas. CI fails when the pinned copy drifts from the server's. |
| `@narada/core` | The client. No platform imports. |
| `@narada/web` | Browser WebSocket, IndexedDB store (through Dexie), leader election across tabs. |
| `@narada/react-native` | React Native WebSocket, SQLite store, push token pass-through. |
| `@narada/nitro` | NitroUI socket (patched `nitro-networking` until upstream merges), SQLite store on a new NitroUI SQLite module, push token pass-through. |
| `@narada/react` | Provider and hooks. Imports neither `react-native` nor `react-dom`. |
| `@narada/ui-native` | Expo/React Native UI kit. |
| `@narada/ui-web` | React DOM UI kit. |
| `@narada/calls` | Stage 4. Wraps LiveKit's React and React Native UI. The core never depends on LiveKit. |
| `apps/demo-native`, `apps/demo-web`, `apps/demo-host`, `examples/nitro` | Demo apps, the demo host backend (about 100 lines, including its token and admin API helpers), and the NitroUI example. |

**NitroUI specifics.**

*   **Socket.** The `nitro-networking` source shows both native layers already support subprotocols and close codes; only the JavaScript surface drops them. The subprotocol half is upstream as margelo/nitro-ui#1253, and close codes are #996.
*   **Storage.** NitroUI ships no SQLite module. Its only storage package, `nitro-mmkv`, has no transactions, and React Native SQLite modules target React Native's Nitro runtime and autolinking, not `nitro-core`. The adapter therefore includes a NitroUI module wrapping SQLite in C++, shared by iOS and Android. It exposes only what the store interface needs: open, execute, query and transactions. Proving that it builds is the first task of stage 1's NitroUI work.

#### Core design

*   **Connection.** The core wraps phoenix.js, which already handles heartbeats, rejoining and presence diffs, and gives it a custom transport from the runtime adapter. The core fetches a fresh socket ticket before every connect and passes it as the subprotocol.
*   **Writes over HTTP, reads over the socket.** Every write the outbox makes goes over HTTP: an HTTP response carries a status code and a full error object, and HTTP works while the socket reconnects. Every write already carries an operation id (`client_message_id` for sends), so a retry is safe. The socket carries room events, inbox and presence updates, and typing. Delivered receipts and typing are best-effort socket pushes outside the outbox.
*   **Room timelines with holes.** Each room's cache is a list of contiguous message ranges.
    *   A live event that continues the newest range is applied.
    *   A gap in the sequence buffers newer events and replays the missing ones through `GET /rooms/{room_id}/events` first.
    *   When a gap is larger than one history page (`history_limit_max`), the newest page is loaded and the gap is recorded as a hole instead of being replayed.
*   **After a full resync**, the SDK drops its cached message ranges, keeping the outbox, and refetches each room when it is opened. Hides and deletions made while the device was away are then not shown.
*   **The outbox is a graph of dependent actions**, not a flat queue.
    *   Sends in one room go one at a time and in order.
    *   An edit to a send that is still queued rewrites that send's body instead of adding an entry.
    *   An edit to a sent message waits for its send to return a message id, and a second edit waits for the revision the first returns.
    *   Reactions on the same message collapse to their last state.
    *   Each entry has a status (`queued`, `sending`, `sent`, `failed`) and, on failure, the error code and the catalog's action.
*   **One transaction per change.** A message, its outbox entry and its room's cursor are written together, so the runtime adapter's store interface requires transactions. The cache and the outbox are stored separately. The cache can be dropped and rebuilt when the SDK upgrades; the outbox is migrated.
*   **One leader tab on the web.** One tab holds the socket and runs the outbox, chosen through the Web Locks API. Other tabs read the shared IndexedDB store, write their own outbox entries in their own transaction, and only signal the leader over a BroadcastChannel, so no write lives only in memory.
*   **Codec boundary.** Message text passes through a single codec boundary, so the kits build previews from decoded text and never use server-generated previews.
*   **Debugging.** Namespaced logs with message text and tokens removed, an inspector API, and a "reset local data" action.

#### Input notes for the stage 1 design

Raised in review; the stage 1 design decides them:

*   On close code 1009 (frame too large), never resend the same frame.
*   A queued send whose upload session was abandoned (after 24 hours) needs to re-upload from the local file.
*   Delivered receipts should be coalesced (for example once per room per second, for the newest message) to stay within the `receipt` limit.
*   An IndexedDB `versionchange` from a newer SDK in another tab: an older tab should close the database, give up the lock and reload.
*   A browser without Web Locks or BroadcastChannel needs a single-tab mode.
*   Logout should revoke the device, then close the database in every tab before deleting it.
*   Outbox migrations need a test per schema version.
*   The inspector shows connection state, each room's cursor against the server's latest sequence, and outbox entries with attempts and last error.

#### Public API

As the hooks see it:

*   `createClient({ serverUrl, getToken, adapter })`
*   `<NaradaProvider client>`
*   `useInbox()`, `useRoom(roomId)`, `useMessages(roomId)`, `useSend(roomId)`, `useTyping(roomId)`, `usePresence(userIds)`, `useConnection()`

Messages expose a status (`pending`, `sent`, `failed`) and a `retry()`. `pending` covers the outbox's `queued` and `sending`. Nothing exposes sequences, cursors or revisions.

#### Server version check

At start the core calls `GET /server`, compares `feature_level` with its minimum (4), and reads `features`. These are SDK error types, not server catalog codes:

| SDK error | When | Carries |
|---|---|---|
| `server_too_old` | At start, when `feature_level` is below the minimum. The client does not start. | `required`, `actual` |
| `not_supported` | When a feature is used that `features` doesn't list, or lists as off. No request is made. | `feature`, `reason`: `absent` or `operator_off` |

### Contract changes by stage

| Stage | Server contract change |
|---|---|
| 0a | Send with attachments and the message `attachments` field (level 2); hide route and `message_hides` in sync (level 3); `features` object (level 4); paged first sync (behaviour only, no level change) |
| 0b | Rate-limit classes in `limits.rate_limits` and new `rate_limited` responses (level 5) |
| 1 | None |
| 2a | Device push fields; per-device push delivery; `features.push`; `push_enabled` on devices |
| 2b | List attachments in a room (media gallery) |
| 3 | Search across rooms; disappearing messages with server-enforced timers |
| 4 | Operator calls switch and LiveKit settings, `features.calls`, call-token route, call events, `calls_unavailable` error, per-room call switch in room policy |

## Alternatives Considered

### Alternative A: Ship stage 1 against today's server, with no server changes

*   **Pros**: The SDK starts sooner and works with every feature level 1 server.
*   **Cons**: Messages with attachments would appear without their files for a moment, hidden messages would not reach other devices, and large accounts would get an unbounded first sync. The SDK would carry workarounds for each, then drop them later.
*   **Reason for Rejection**: No released client depends on feature level 1 yet. Fixing the gaps on the server now means the SDK's first release carries no workarounds that a later release would have to remove.

### Alternative B: One UI kit through react-native-web

*   **Pros**: One set of components for native and web.
*   **Cons**: Components are styled through React Native's `StyleSheet`, not CSS, so web styling tools do not apply directly. Phone-first layouts need separate wide-screen variants. The kit would still not run on NitroUI.
*   **Reason for Rejection**: The shared logic lives in the hooks, so a second kit adds only components, and the web kit can use CSS and wide-screen layouts.

### Alternative C: A UI kit for NitroUI as well (three kits)

*   **Pros**: NitroUI apps get ready-made screens.
*   **Cons**: A third kit to build, test and keep in step. NitroUI components don't render in Expo, and Expo components don't render in NitroUI.
*   **Reason for Rejection**: NitroUI apps build their own screens on the hooks; a small example keeps the adapter tested.

### Alternative D: Write our own socket client instead of wrapping phoenix.js

*   **Pros**: Full control and no dependency.
*   **Cons**: Re-implementing heartbeats, join and rejoin, reply tracking and presence diffs that phoenix.js already does and that the server is tested against.
*   **Reason for Rejection**: phoenix.js accepts a custom transport, which is the only piece that differs per runtime. Narada-specific logic (gap replay, outbox, sync) sits above it either way.

### Alternative E: Key-value storage (MMKV) instead of a transactional store

*   **Pros**: MMKV ships with NitroUI as `nitro-mmkv`, so no new native module is needed.
*   **Cons**: No transactions. A crash between writing a message and advancing the room cursor leaves the cursor ahead of a message that was never stored, and the message is lost for that device until a full resync.
*   **Reason for Rejection**: Correctness needs a message, its outbox entry and the cursor written together.

### Alternative F: A flat outbox queue

*   **Pros**: Simple to build.
*   **Cons**: An edit sent before its message exists fails, two offline edits conflict on revision, and repeated reaction toggles send every intermediate state.
*   **Reason for Rejection**: Offline edits and reactions are part of CUJ 2; they need dependencies between entries.

### Alternative G: Send writes over the socket

*   **Pros**: Lower per-message overhead on an open connection.
*   **Cons**: No writes while the socket reconnects, and channel replies carry less than the HTTP error object.
*   **Reason for Rejection**: The outbox must keep working across reconnects. If HTTP send overhead keeps a stage 0b target from being met, sending over the socket can be added later behind the same outbox.

### Alternative H: Freeze a server-side snapshot for the paged first sync

*   **Pros**: Each room appears exactly once.
*   **Cons**: The server would hold snapshot state per syncing user, or run a long read transaction across many requests.
*   **Reason for Rejection**: Each room's `version` already lets the client apply a duplicate safely, so the server can stay stateless between pages.

### Alternative I: Keep one push job per recipient

*   **Pros**: No new worker.
*   **Cons**: A retry after one device fails notifies every device of that user again.
*   **Reason for Rejection**: CUJ 4 needs one notification per device.

### Alternative J: Expo push only

*   **Pros**: One adapter; Expo handles APNs and FCM.
*   **Cons**: Apps not built with Expo, including NitroUI apps, can't use it, and it adds a third party between the server and the device.
*   **Reason for Rejection**: NitroUI and bare React Native apps can't use Expo push, and direct APNs and FCM remove a third party from the delivery path.

### Alternative K: Server-side link previews

*   **Pros**: Previews work for clients that don't build them.
*   **Cons**: The server would fetch arbitrary URLs, which needs protection against reaching internal addresses, and it would read message text, which conflicts with later end-to-end encryption.
*   **Reason for Rejection**: Building previews on the sender's device, as Signal does, avoids both.

### Alternative L: Generic load tools (k6, Tsung) for the harness

*   **Pros**: Existing tools with reporting.
*   **Cons**: k6 runs a JavaScript VM per simulated user, which makes 25,000 connections expensive on one load machine, and neither speaks Phoenix channel frames without custom scripting.
*   **Reason for Rejection**: An Elixir harness runs one lightweight process per connection and can reuse the server's frame format and admin API.

### Alternative M: SDKs inside the server repository

*   **Pros**: One repository; contract changes and SDK changes in one pull request.
*   **Cons**: One tree would mix AGPL-3.0 and Apache-2.0 code under per-directory licence files. Release cycles differ.
*   **Reason for Rejection**: Separate repositories keep each licence unambiguous and let releases move independently; the pinned OpenAPI copy and its drift check keep them in step.

### Alternative N: SQLite on OPFS (WebAssembly) for the web store

*   **Pros**: One SQL store interface for every runtime.
*   **Cons**: The VFS that needs no special headers allows one connection at a time, so follower tabs could not read the store. The multi-connection VFS needs COOP and COEP headers on every host page. It adds about 1 MB of WebAssembly.
*   **Reason for Rejection**: Follower tabs need concurrent reads, and the SDK can't require headers on the host's pages. IndexedDB through Dexie gives both.

### Alternative O: A SharedWorker holds the socket

*   **Pros**: One socket for all tabs with no leader election.
*   **Cons**: Chrome for Android has no SharedWorker.
*   **Reason for Rejection**: The leader-tab path is needed for Chrome for Android anyway, so a second mechanism only adds code.

## Risks & Mitigations

| Risk | Category | Impact | Mitigation |
|---|---|---|---|
| A stage 0b target can't be met | Schedule | Stage 2a waits on open-ended optimisation | Targets are fixed; a missed target is recorded at the measured number with an issue, and performance fixes gate nothing (Goal 6) |
| New rate limits throttle SDK recovery traffic | Correctness | Cold start or gap replay hits `rate_limited` | Defaults sized from worst-case recovery traffic; receipts coalesced in the SDK; a Goal 2 check runs with default limits |
| Upstream rejects the NitroUI socket patch | Dependency | NitroUI adapter blocked | The client repository carries the patched module |
| The NitroUI SQLite module doesn't build in `nitro-core` | Dependency | NitroUI adapter has no store | Proved first in stage 1. MMKV is not a fallback (Alternative E); if the module can't be built, the NitroUI adapter waits |
| Contract drift between the server and client repositories | Correctness | SDK codes against a stale contract | Pinned OpenAPI copy with a drift check in client CI |
| An outbox migration fails on an SDK upgrade | Data loss | Queued sends lost | Versioned outbox migrations with a test per version; the cache is dropped and rebuilt, never migrated |
| A browser lacks Web Locks or BroadcastChannel | Compatibility | Two tabs run two outboxes | Single-tab mode with a warning |
| The load harness is the bottleneck | Measurement | Numbers measure the generator, not the server | Report load generator CPU; a run counts only below 70 % |
| Rate limits are counted per node | Security | A cluster allows N times the limit | Documented; a shared limit is a future improvement |
| Failed authentication floods | Security | CPU spent verifying bad tokens | Per-IP limits at the reverse proxy, stated in the threat model and README |
| Push provider failures and credentials | Operations | Lost or duplicate notifications | Deferred to the stage 2a design with the requirements listed above |

--------------------------------------------------------------------------------

## Non-Functional Requirements

*   **Security & Privacy**
    *   Push credentials (stage 2a) and LiveKit secrets (stage 4) come from environment variables or files named by them, are never logged, and are checked by `server/scripts/ci/prod-config-check.sh`.
    *   `push_token` stays out of every API response, as it is today.
    *   Notification text is fixed; only `room_id`, `message_id` and the message `kind` leave the server in a push payload.
    *   Redacted messages show no attachment metadata, because `attachments` is built from live rows, not stored payloads.
    *   The load harness creates its own users and rooms and runs only against a machine built for it, never against a server with real users.
*   **Performance & Latency**
    *   The stage 0b targets in Goal 6, measured by the harness.
    *   Each change made to meet a target lands as its own pull request with the harness numbers before and after in its description.
*   **Rollout & Rollback**
    *   Every contract change is additive. A feature level 1 client keeps working against a stage 0 server: the separate attach route stays unchanged, and a client that follows `next_cursor` until `has_more` is false receives every room across the first-sync pages.
    *   Stage 0 adds new migrations and leaves the baseline migrations untouched, so it works before and after v0.1.0 is tagged. Each new migration has a working `down`, checked by CI's rollback-and-migrate step.
    *   Calls stay off throughout stages 0–3 and push is off until configured in 2a, so upgrading changes nothing for an operator who sets nothing.

--------------------------------------------------------------------------------

### Additional Resources

*   [client-api-v1.md](client-api-v1.md): the client contract this builds on.
*   [openapi.yaml](../openapi.yaml), [realtime.md](../protocol/realtime.md), [errors.md](../protocol/errors.md), [changelog.md](../changelog.md), and the README's [API stability](../../README.md#api-stability) section.
*   [OWASP ASVS 4.0.3](https://owasp.org/www-project-application-security-verification-standard/).
*   [nitro-ui](https://github.com/margelo/nitro-ui) and its `packages/nitro-networking` source; [margelo/nitro-ui#1253](https://github.com/margelo/nitro-ui/pull/1253).
*   [phoenix.js](https://hexdocs.pm/phoenix/js/), [LiveKit components](https://docs.livekit.io/reference/components/react/), [APNs provider API](https://developer.apple.com/documentation/usernotifications/sending-notification-requests-to-apns), [FCM HTTP v1](https://firebase.google.com/docs/reference/fcm/rest/v1/projects.messages), [Expo push service and receipts](https://docs.expo.dev/push-notifications/sending-notifications/).

### Future Improvements

*   **Writes over the socket** behind the same outbox, if HTTP send overhead keeps a stage 0b target from being met.
*   **Multi-node benchmarks** and a shared rate limit across a cluster (today's limits are per node).
*   **An iOS notification service extension** in the kits, to show message text in notifications once encryption exists.

--------------------------------------------------------------------------------

## Detailed Implementation Plan (stages 0a and 0b, server)

All paths are from the repository root. `bench/` is a new top-level directory. In test headings, `test/` means `server/test/`. "The README" is the root `README.md`.

**Pull requests and merge order.**

*   Groups 1–9 are one pull request each. Group 6b (the baseline) is its own pull request. Group 10 onward is a series of separate pull requests.
*   Stage 0b work can start at the same time as stage 0a. Some groups depend on others:

| Group | Merges after | Why |
|---|---|---|
| 1, 2, 3, 4 | the previous 0a group | `@feature_level` rises 2, 3, 4 in order |
| 5 | 1 | its send event reports the attachment count |
| 6 | 3 | the `sync` scenario pages a snapshot |
| 6b | 6 | needs the harness and the reference setup; deferred until the machines exist |
| 7 | 2 and 4 | classifies the hide route; sets level 5 after level 4 |
| 8, 9 | nothing | independent |

**Contract changes, feature levels and docs.**

| Group | Contract change | `feature_level` | Docs updated in the same pull request |
|---|---|---|---|
| 1 | Send with attachments, message `attachments` | 2 | `docs/changelog.md`, `docs/openapi.yaml`, `docs/protocol/realtime.md` |
| 2 | Hide route, `message_hides` | 3 | `docs/changelog.md`, `docs/openapi.yaml`, `docs/protocol/realtime.md` |
| 3 | Paged first sync (behaviour inside the existing contract) | unchanged | `docs/changelog.md` (note under the current level), `docs/protocol/realtime.md` |
| 4 | `features` object | 4 | `docs/changelog.md`, `docs/openapi.yaml`, the README |
| 7 | Rate-limit classes in `/server`, `429` on every client operation | 5 | `docs/changelog.md`, `docs/openapi.yaml`, `docs/protocol/realtime.md`, the README Configuration table |

The existing OpenAPI coverage, response and realtime doc tests must keep passing in each of these.

**The reference setup** is the pair of machines described in Goal 6: a 4 vCPU, 8 GB server machine running Narada and Postgres in Docker, and a separate load machine in the same region.

### Group 1: Send with attachments in one call (stage 0a, feature level 2)

#### `server/priv/repo/migrations/20261207000001_add_position_to_attachments.exs` (Create)
*   Add `attachments.position smallint NOT NULL DEFAULT 0`. Existing rows keep 0 and fall back to `inserted_at` order. `down` drops the column.

#### `server/lib/narada/attachments/attachment.ex` and `server/lib/narada/chat/message.ex` (Modify)
*   `Attachment` gains `position`.
*   `Message` gains `has_many :attachments`, filtered to `deletion_state == "active"` and ordered by `(position, inserted_at)`.

#### `server/lib/narada_web/params.ex` and `server/lib/narada_web/message_params.ex` (Modify)
*   A new param type accepts a list of 0–10 UUIDs and rejects duplicates. (The existing `{:uuid_list, max}` rejects `[]` and silently removes duplicates, so it stays as it is for the attach route.)
*   `MessageParams` parses optional `attachments` with it. More than 10 gives `invalid_request` with reason `too_many_attachments`. A non-list, a non-UUID value or a duplicate gives `invalid_request` with reason `invalid_upload_ids`. Both reasons already exist.
*   The admin `POST /admin/v1/rooms/:room_id/messages` doesn't accept `attachments`.

#### `server/lib/narada/chat/message_params.ex` (Modify)
*   `Send` gains `attachments` (default `[]`). `fingerprint_input` includes `"attachments" => ids` in client order. The existing `compact/2` drops the default `[]`, so sends without attachments keep their current fingerprints.

#### `server/lib/narada/attachments.ex` (Modify)
*   Extract `attach_sessions_multi(multi, message_step, room_id, sender_id, session_ids)`. It adds one `Multi.run` step that:
    *   reads the message from `changes[message_step]`;
    *   locks the sessions with the Multi's `repo`, using the same owner, room and `verified` filter as `lock_sessions/3`;
    *   inserts one attachment row per session with `position` set from the list index.
*   Any session that is missing, foreign, unverified or already attached fails the step with `upload_invalid_state`, exactly as `attach/4` does today.
*   `attach/4` keeps its own transaction and its `attachment.attached` event. It calls the same row-insert code, with positions continuing from the message's current maximum.
*   Add `active_by_message_ids(repo, message_ids)`: one query returning `%{message_id => [attachment rows in order]}`.

#### `server/lib/narada/chat.ex` (Modify)
*   `message_multi` order:
    1.  The idempotent-resend lookup. A resend returns the original message and checks no sessions.
    2.  For a new send with non-empty `attachments`: return `storage_not_configured` if `Narada.Storage.configured?()` is false.
    3.  Insert the message.
    4.  `attach_sessions_multi` after the message insert.
*   `custom` is not touched. The stored `message.created` payload carries no attachments. No `attachment.attached` event is written for a one-call send.
*   Preload `:attachments` wherever `:reactions` and `:receipts` are preloaded for rendering: `do_send`, `finish_message_mutation` and `search_messages_v1`.

#### `server/lib/narada/ledger.ex` (Modify)
*   `history/3` preloads `:attachments` next to `[:reactions, :receipts]`.

#### `server/lib/narada/ledger/event_type.ex`, `server/lib/narada_web/controllers/room_event_json.ex`, `server/lib/narada_web/realtime.ex`, `server/lib/narada/ledger/event_dispatcher.ex` (Modify)
*   Add `EventType.render/3`, which takes `(type, payload, attachments_by_message_id)`. For `message.created` and `message.edited` it sets `attachments` from the map: `[]` when the message has none, or when the payload is redacted. `render/2` stays as `render(type, payload, %{})`. `EventType` stays pure.
*   `RoomEventJSON.event/2` takes the map. `RoomEventJSON.index/1` (the `/events` page) loads it once per page with `Attachments.active_by_message_ids/2`.
*   `EventDispatcher.dispatch/1` loads it once per dispatch batch and passes it through `Realtime.room_event/3`.

#### `server/lib/narada_web/controllers/message_json.ex` and `server/lib/narada_web/controllers/admin/message_controller.ex` (Modify)
*   `MessageJSON.message/1` renders `attachments: [{id, content_type, size_bytes, filename, metadata}]` from the preloaded association. A deleted or redacted message renders `[]`.
*   The admin create path preloads the association before rendering.

#### `server/lib/narada_web/controllers/server_json.ex` (Modify)
*   `@feature_level 2`.

#### Tests (Modify)
Files: `test/narada/attachments_test.exs`, `test/narada/message_rules_test.exs`, `test/narada/event_type_test.exs`, `test/narada_web/message_params_test.exs`, `test/narada_web/controllers/room_controller_test.exs`, `test/narada_web/controllers/server_controller_test.exs`, `test/narada_web/channels/room_channel_test.exs`, `test/narada_web/wire_shapes_test.exs`, `test/narada_web/realtime_doc_test.exs`.
*   Send with two verified sessions creates the message and both attachments in one transaction. The broadcast `message.created`, the HTTP reply, `/history` and `/events` all show them in client order.
*   An unverified, foreign, missing or already-attached session gives `upload_invalid_state`, and no message is created.
*   More than 10 ids gives `invalid_request` with reason `too_many_attachments`. A duplicate gives `invalid_upload_ids`.
*   Storage off gives `storage_not_configured`.
*   A resend with the same ids returns the original, even after storage is switched off. A resend with different ids is `operation_conflict`.
*   Events stored before level 2 render `attachments`. A deleted attachment drops out. A deleted message and a redacted message render `[]`.
*   The existing fingerprint golden vectors still pass. A new vector fixes the fingerprint of a send with two attachment ids.
*   `server_controller_test` expects `feature_level` 2.
*   `realtime_doc_test` passes with `attachments` added to the `message.created` and `message.edited` payload schemas.

### Group 2: Hide route and hidden messages in sync (stage 0a, feature level 3)

#### `server/lib/narada_web/router.ex` and `server/lib/narada_web/controllers/room_controller.ex` (Modify)
*   `POST /api/v1/rooms/:room_id/messages/:message_id/hide` → `RoomController.hide_message`, which calls `Chat.hide_message/3`. It returns 204 and maps errors exactly as the `message:hide` channel event does.

#### `server/lib/narada/chat.ex` (Modify)
*   `hide_message/3` appends the `message.hidden` sync entry and broadcasts `inbox.updated` only when the hide row was newly inserted. Today it does both on every call, because the insert uses `on_conflict: :nothing`. A repeated hide still returns success.

#### `server/lib/narada/sync.ex` and `server/lib/narada_web/controllers/sync_json.ex` (Modify)
*   `changed_rooms/1` returns `{rooms, removals, message_hides}`. `message_hides` holds `{room_id, message_id}` for each `message.hidden` entry in the page, in sync order. The room is still counted as changed.
*   `SyncJSON` renders `data.message_hides`, next to `rooms` and `removals`. Snapshot pages have an empty list.

#### `server/lib/narada_web/controllers/server_json.ex` (Modify)
*   `@feature_level 3`.

#### Tests (Modify)
Files: `test/narada_web/controllers/room_controller_test.exs`, `test/narada_web/controllers/paging_sync_test.exs`, `test/narada_web/controllers/server_controller_test.exs`.
*   The route hides the message for the caller only. Hiding twice returns 204 both times.
*   When the room policy forbids hiding, the route returns the same error code as the channel event.
*   A second device's incremental sync returns the hide once, even after repeated hides across pages. Other members' syncs don't include it.

### Group 3: Paged first sync (stage 0a, no level change)

#### `server/lib/narada/sync.ex` (Modify)
*   `fetch(user_id, cursor, opts)` keeps its signature. `opts[:limit]` now also applies to snapshot pages, with the existing default (100) and maximum (200).
*   Cursor decoding stays inside `Narada.Sync`. `decode_any_cursor/2` returns one of:
    *   `{:snapshot, high_water, last_room_id}`, verified with salt `"user sync snapshot v1"` and `max_age: 3600`;
    *   `{:incremental, sequence}`, verified with the existing salt;
    *   `{:error, :sync_cursor_expired}` for anything else.
*   `snapshot_page/4` implements the snapshot cursor contract in the Technical Plan.
*   The existing `room_members` indexes serve the query. An index is added in a Group 10 pull request only if the `sync` scenario misses its Goal 6 target.
*   `server/lib/narada_web/controllers/sync_controller.ex` doesn't change.

#### Tests (Modify)
Files: `test/narada_web/controllers/paging_sync_test.exs`, `test/narada_web/channels/inbox_channel_test.exs` (which calls `Sync.fetch(user, nil, [])`).
*   A snapshot over 250 rooms with limit 100 returns 100, 100 and 50 rooms, with `has_more` true, true, false and `full_resync` true on each page. No room is skipped.
*   A user with zero rooms gets one empty page. A user with exactly 100 rooms gets one page with `has_more: false`.
*   A room changed mid-snapshot is reported by the following incremental call.
*   A tampered, foreign or expired snapshot cursor returns 409 `sync_cursor_expired`.

### Group 4: `features` object (stage 0a, feature level 4)

#### `server/lib/narada_web/controllers/server_json.ex` (Modify)
*   Render `features: %{attachments: %{enabled: Narada.Storage.configured?()}}`; `@feature_level 4`.
*   Do not create a `Narada.Features` module in this group. Stage 2a adds it with the second key.

#### Tests (Modify)
File: `test/narada_web/controllers/server_controller_test.exs`.
*   `features` is always present. `attachments.enabled` follows the storage configuration. There are no `push` or `calls` keys. `feature_level` is 4.

### Group 5: Telemetry events (stage 0b)

#### `server/lib/narada/chat.ex` and `server/lib/narada/ledger/event_dispatcher.ex` (Modify)
Both events are emitted with `:telemetry.execute/3` (not `span`), on success and on idempotent resend. Admin sends are included.

| Event | Measurements | Metadata |
|---|---|---|
| `[:narada, :message, :send, :stop]` | `duration` (native time units) around the send transaction | `replayed` (boolean), `attachment_count` |
| `[:narada, :ledger, :dispatch]` | `insert_to_broadcast_us`: microseconds from the event row's `inserted_at` to the broadcast | `type` (event type) |

`inserted_at` comes from the application clock, so dispatch on another node includes clock skew. The harness runs one node.

#### `server/lib/narada/bench_metrics.ex` (Create), `server/lib/narada/application.ex`, `server/lib/narada/config.ex`, `server/config/runtime.exs` (Modify)
*   When `NARADA_BENCH_METRICS=true`, a telemetry handler keeps the two measurements in a rolling window. Every 10 seconds it logs one JSON line tagged `bench_metrics`, with count, median, p95 and p99 per event. It is off by default, adds no route, and changes no contract.

#### `server/lib/narada_web/telemetry.ex` (Modify)
*   Add summaries for both events, so LiveDashboard shows them in development.

#### `test/narada/telemetry_events_test.exs` (Create)
*   Attach handlers and assert each event fires once per send or dispatch, with the documented measurements and metadata.
*   With bench metrics on, one summary line is logged per interval.

### Group 6: Load harness (stage 0b)

#### `bench/` (Create)
*   A separate Mix project, not part of the server release. Its only dependencies are `mint_web_socket`, `req` and `jason`.
*   **Entry point:** `mix bench.run --scenario S --users N --rate R --duration D --url URL --report PATH`, with the admin key in `BENCH_ADMIN_KEY`. Every option except `--scenario`, `--url` and `--report` defaults to the full-size value in the scenario table.
*   **Server settings the harness needs:**
    *   `NARADA_AUTH_MODE=hs256` and `NARADA_ADMIN_TOKEN_MINT=true`;
    *   `NARADA_RATE_LIMIT_SEND` raised above the per-user send rate;
    *   `NARADA_BENCH_METRICS=true`.
*   `bench/lib/bench/setup.ex`: creates N users and their rooms in the load profile's mix, through `PUT /admin/v1/rooms/by-key/:external_key` with `members`, which creates the users. It then mints tokens through `POST /admin/v1/tokens`. Each user is in exactly one room.
*   `bench/lib/bench/client.ex`: one process per simulated user. It:
    *   fetches a ticket from `POST /api/v1/socket-ticket` and opens the socket with the ticket subprotocol;
    *   joins `inbox:<user_id>`, `presence:<user_id>` (with an `activity` param) and its one `room:<room_id>`, using Phoenix V2 frames;
    *   sends heartbeats every 30 seconds, and receipts and typing at the load profile's rates;
    *   records the arrival time of every `message.created` `room.event` by `client_message_id`.
*   `bench/lib/bench/sender.ex`: holds the target send rate over `POST /api/v1/rooms/:room_id/messages` with fresh `client_message_id`s, drawing senders evenly from all users.
    *   **Send-to-receive** is the time from just before the HTTP request to each other member's first arrival of the matching `message.created`.
    *   Each send gives one sample per other member, and percentiles are taken over all samples.
    *   A message some member never receives within 10 seconds counts as undelivered.
*   `bench/lib/bench/scenarios/*.ex`. Options scale each scenario; the defaults are the full size:

    | Scenario | Default |
    |---|---|
    | `connections` | ramp to 25,000 users at 500 per second, hold 10 minutes |
    | `throughput` | 25,000 users connected, hold 1,000 sends per second for 10 minutes |
    | `sync` | complete first sync of an account in 1,000 rooms, 20 times; the target applies to the slowest run |
    | `mixed` | `connections` and `throughput` together, plus one `sync` run per minute |

*   `bench/scripts/server-stats.sh`: the operator runs it on the server machine during a run. Every 5 seconds it samples `docker stats` (CPU, memory) for the Narada and Postgres containers, collects the `bench_metrics` log lines, and writes one JSON file.
*   `bench/lib/bench/report.ex`: merges the load machine's measurements with that file, given as `--server-stats PATH`. It writes a JSON report with:
    *   the scenario options and the room mix used;
    *   connections held and sends per second;
    *   median, p95 and p99 send-to-receive latency, and the undelivered count;
    *   first-sync durations (median and slowest);
    *   error counts by code;
    *   server CPU and RSS, and the `bench_metrics` summaries;
    *   load machine CPU;
    *   `valid`, which is false if load machine CPU went above 70 %.
*   `bench/README.md`: how to provision the reference setup, the server settings above, how to run each scenario and `server-stats.sh`, how to read the report, and the fixed Goal 6 targets.

#### `server/compose.bench.yaml` (Create) and `.github/workflows/ci.yml` (Modify)
*   `compose.bench.yaml` extends the smoke stack with the server settings above and a `bench` service that runs the harness against `http://narada:4000`, with the smoke stack's admin key.
*   A `bench` CI job starts the stack with `docker compose -f server/compose.smoke.yaml -f server/compose.bench.yaml up -d --wait`, then runs `mix bench.run --scenario mixed --users 50 --rate 10 --duration 60 …` in the `bench` service.
*   The job fails if the harness exits non-zero, any error count is above zero, or any message is undelivered.

### Group 6b: Baseline (stage 0b)

#### `bench/baseline/<run-date>-baseline.json` (Create)
*   The first full `mixed` run on the reference setup, with `valid: true`.
*   The pull request description lists each Goal 6 target with its measured value and "met" or "missed". The author opens one issue per missed target and links it there.
*   This group waits on the open question about who provisions the machines; nothing else waits on it. It is deferred: no machines exist as of 2026-12-06. Stage 0b closes without it, and the baseline lands whenever the machines do.

### Group 7: Rate limits on every route and socket event (stage 0b, feature level 5)

#### `server/lib/narada/limits.ex` and `server/lib/narada/config.ex` (Modify)
*   `rate_limit_actions/0` gains six classes. `@rate_limits` gains their defaults, per user per minute per node:

    | Class | Default |
    |---|---|
    | `read` | 600 |
    | `write` | 120 |
    | `sync` | 120 |
    | `socket_ticket` | 30 |
    | `receipt` | 600 |
    | `presence` | 60 |

*   The guard on `Config.rate_limit!/2` is built from `Narada.Limits.rate_limit_actions()` instead of the four literal atoms. Without that change, boot raises `FunctionClauseError`, because `server/config/runtime.exs` already parses every action. `runtime.exs` doesn't change.
*   Each class is set through `NARADA_RATE_LIMIT_<CLASS>`, like the existing `send`, `reaction`, `upload` and `typing`. For example, `NARADA_RATE_LIMIT_SOCKET_TICKET=30`.

#### `server/lib/narada_web/rate_limit_classes.ex` (Create)
*   `NaradaWeb.RateLimitClasses` holds `%{{controller, action} => class}` for every `/api/v1` route, and `for/2` looks one up:

| Class | Routes |
|---|---|
| `read` | `GET /server`, `GET /rooms/:room_id`, `GET /rooms/:room_id/history`, `GET /rooms/:room_id/events`, `GET /rooms/:room_id/search`, `GET /users`, `GET /devices`, `GET /attachments/:attachment_id/download` |
| `write` | `POST /rooms/:room_id/hide`, `PATCH /rooms/:room_id/me`, `DELETE /rooms/:room_id/members/:user_id`, `PATCH /rooms/:room_id/messages/:message_id`, `DELETE /rooms/:room_id/messages/:message_id`, `POST /rooms/:room_id/messages/:message_id/hide`, `POST /messages/:message_id/reports`, `PUT /devices/current`, `DELETE /devices/current`, `PATCH /devices/current/checkpoints`, `DELETE /attachments/:attachment_id` |
| `sync` | `GET /sync`, `GET /inbox` |
| `socket_ticket` | `POST /socket-ticket` |
| `receipt` | `POST /rooms/:room_id/read` |
| `send` (existing) | `POST /rooms/:room_id/messages` |
| `reaction` (existing) | `PUT /rooms/:room_id/messages/:message_id/reaction` |
| `upload` (existing) | `POST /rooms/:room_id/uploads`, `POST /uploads/:upload_id/complete`, `POST /messages/:message_id/attachments` |

`/admin/v1` routes are exempt, because the host backend holding the admin key is trusted.

#### `server/lib/narada_web/router.ex`, `server/lib/narada_web/plugs/rate_limit.ex` and the controllers (Modify)
*   One `RateLimit` plug in the `:api` pipeline, after authentication, looks up the class from `conn.private.phoenix_controller` and `phoenix_action` through `RateLimitClasses.for/2`.
*   The per-controller `plug ... when action in [...]` lines are removed.

#### `server/lib/narada_web/channels/room_channel.ex`, `presence_channel.ex` (Modify)
*   Each channel exposes `event_classes/0`, a map from every client event it handles to its class:
    *   `message:send` → `send`;
    *   `reaction:set` → `reaction`;
    *   `typing` → `typing`;
    *   `message:edit`, `message:delete`, `message:hide` → `write`;
    *   `receipt:read`, `receipt:delivered` → `receipt`;
    *   presence `query`, `intent:set`, `activity:set` → `presence`.
*   `handle_in` checks the class before running the event. A limited `typing` or `receipt:delivered` is dropped silently, as `typing` is today. Any other limited event replies with `rate_limited`.

#### `server/lib/narada_web/controllers/server_json.ex` (Modify)
*   `limits.rate_limits` lists every class; it already renders `rate_limit_actions/0`. Set `@feature_level 5`.

#### `server/scripts/ci/prod-config-check.sh` (Modify)
*   Export `NARADA_RATE_LIMIT_<CLASS>` for each new class, and extend the expected exact map to all ten classes.

#### Tests
*   Modify: `test/narada/rate_limit_test.exs`, `test/narada/config_test.exs`, `test/narada_web/controllers/server_controller_test.exs`.
*   Create: `test/narada_web/rate_limit_coverage_test.exs`, `test/narada_web/rate_limit_recovery_test.exs`.
*   The coverage test:
    *   iterates `Phoenix.Router.routes(NaradaWeb.Router)` and fails if any `/api/v1` route has no entry in `RateLimitClasses`;
    *   fails if `RoomChannel.event_classes/0` and `PresenceChannel.event_classes/0` together don't cover `NaradaWeb.Realtime.client_events/0`.
*   The recovery test runs these with default limits and asserts that no response is `rate_limited`:
    *   a cold-start sync of 1,000 rooms;
    *   a 1,000-event `/events` catch-up;
    *   delivered and read receipts for 100 messages in a 20-member room, coalesced as the SDK does.
*   `config_test` covers parsing of each new class. `server_controller_test` expects ten classes and `feature_level` 5.
*   `docs/openapi.yaml` gains a `429` `rate_limited` response on every client operation, and the `rate_limits` schema's `required` list gains the six classes.

### Group 8: Fuzzing (stage 0b)

#### `server/mix.exs` and `server/test/test_helper.exs` (Modify)
*   Add `{:stream_data, "~> 1.1", only: :test}`.
*   Exclude the `:fuzz` tag by default.

#### `server/lib/narada_web/socket_serializer.ex` (Create), `server/lib/narada_web/endpoint.ex` (Modify)
*   `NaradaWeb.SocketSerializer` wraps `Phoenix.Socket.V2.JSONSerializer`. Its `decode!/2` rescues decode failures and raises nothing. A frame that isn't valid JSON, or isn't a five-element list, makes the socket close with code 1007.
*   The endpoint uses it in place of the V2 serializer.

#### `test/fuzz/params_fuzz_test.exs`, `test/fuzz/socket_frame_fuzz_test.exs` (Create)
*   Feed generated input to every parser of untrusted input:
    *   `NaradaWeb.Params`, `NaradaWeb.MessageParams`, `RoomController.preferences/1`, `Attachments.validate_files/1`, `Chat.parse_upsert/2`;
    *   `Admin.TokenController.validate/1`, `Admin.MessageController.validate/1`;
    *   `Sync.decode_any_cursor/2` and `NaradaWeb.SocketSerializer.decode!/2`.
*   Inputs: nested, huge and wrongly typed JSON values, invalid UTF-8, and arbitrary frames.
*   Property: each parser returns `{:ok, _}` or `{:error, reason}`, where `reason` maps to a code in `docs/protocol/errors.json`, and never raises.
*   All tests are tagged `@tag :fuzz`. Run counts and seed come from `FUZZ_RUNS` and `FUZZ_SEED`.

#### `.github/workflows/ci.yml` (Modify)
*   Pull requests: `mix test --only fuzz` with `FUZZ_RUNS=1000` and a fixed `FUZZ_SEED`.
*   A new `schedule:` trigger (`cron: "0 3 * * *"`) runs a nightly `fuzz` job with `FUZZ_RUNS=10000` and a random seed, which is printed in the log.
*   A failure is any raise or any uncatalogued error.

### Group 9: Threat model and ASVS checklist (stage 0b)

#### `docs/security/threat-model.md` (Create)
*   Assets, trust boundaries (app, host backend, Narada, Postgres, object storage, push providers, LiveKit), entry points, and the threats at each boundary. Each threat has its mitigation or an open item with a linked issue.
*   It records two decisions:
    *   `/admin/v1` is exempt from rate limits, because the host backend is trusted;
    *   the reverse proxy enforces per-IP limits on failed authentication.

#### `docs/security/asvs-l2.md` (Create)
*   Every ASVS 4.0.3 level 2 requirement, with a status:
    *   met (with where);
    *   not applicable (with why);
    *   fixed by a merged pull request (linked);
    *   open (with a linked issue).
*   The group merges with open items tracked as issues.

#### `SECURITY.md` and `README.md` (Modify)
*   `SECURITY.md` links both documents.
*   The README gains a "Deployment" section stating the reverse-proxy rate-limit requirement.

### Group 10 onward: Performance fixes (stage 0b, ongoing)

Each fix for a missed Goal 6 target lands as its own pull request, with the harness report before and after. Examples: batching sync appends for large rooms, or moving dispatch off the request path. Their files can't be listed until the baseline exists, so each pull request carries a short design note. This work isn't part of stage 0b's exit and gates nothing.

### Verification Plan

*   **Build**: `cd server && mix compile --warnings-as-errors`; `cd bench && mix compile --warnings-as-errors`; `server/scripts/ci/prod-config-check.sh`.
*   **Tests**:
    *   `cd server && mix test` against Postgres 15 and 17;
    *   `elixir --sname ci -S mix test --only cluster`;
    *   `mix ecto.rollback --all && mix ecto.migrate`;
    *   `mix test --only fuzz` (Group 8).
*   **Static analysis and lint**: `mix check.static`, which runs compile, `sobelow --config --exit` and `deps.audit`; `mix credo` (advisory); redocly on both OpenAPI files; gitleaks; `scripts/check-hygiene`.
*   **Contract coverage**: the existing OpenAPI coverage, response and realtime doc tests, plus the new rate-limit coverage test, pass on every pull request.
*   **End to end**: the smoke compose stack, plus the 50-user `bench` CI job (Group 6).
*   **Done for stage 0a**: Groups 1–4 merged; `GET /api/v1/server` reports `feature_level` 4 and `features`.
*   **Done for stage 0b**:
    *   Groups 5–9 merged;
    *   Group 6b's baseline report, with each missed Goal 6 target listed and an issue opened, follows once the load machines exist (see Open Questions); it doesn't hold stage 0b open;
    *   Goal 7's documents merged and the fuzz suite green;
    *   `feature_level` is 5.
*   **Stage 2a needs**: Groups 5, 6 and 7, and the threat model from Group 9. Push delivery doesn't depend on the measured throughput, so it doesn't wait for the baseline.

--------------------------------------------------------------------------------
