# Narada client SDK, stage 1

*   **Author:** Narada maintainers
*   **Status:** Draft
*   **Date:** 2026-12-06
*   **Parent design:** [`client-platform.md`](client-platform.md) in the server repository (stages 0a to 4). This document is its stage 1 design: it decides what the parent leaves to "the stage 1 design" and adds the file-level plan.

--------------------------------------------------------------------------------

## Overview

Stage 1 ships the first usable Narada client stack:

*   `@narada/protocol` and `@narada/core`: a TypeScript client that implements the server's `/api/v1` and socket contract, with an offline cache, an outbox and sync;
*   three runtime adapters: `@narada/web`, `@narada/react-native` (Expo dev builds) and `@narada/nitro` (NitroUI);
*   `@narada/react`: a provider and hooks that run unchanged on React DOM, React Native and NitroUI;
*   two UI kits: `@narada/ui-native` (Expo/React Native) and `@narada/ui-web` (React DOM);
*   a demo app on Expo/React Native and the web, a demo host backend, and a small NitroUI example.

All of it lives in a new Apache-2.0 repository. It needs a server at feature level 4 (stage 0a). Level 5 servers work unchanged; `rate_limited` is handled through the error catalog.

Stage 1 makes no server code or contract change. One documentation-only server pull request goes first: it fixes the async `authToken` examples in the server's docs (see Detailed Implementation Plan). Push (2a), voice notes and media gallery (2b), cross-room search (3) and calls (4) come later, each with its own design.

This document lives at `docs/designs/sdk-stage1.md` in the server repository, next to its parent. The client repository links to it.

### Terms

*   **Host:** the app's own backend. It signs users in and issues the JWT that the SDK sends to Narada. `apps/demo-host` is a sample.
*   **NitroUI:** a native UI runtime with its own React reconciler. It has no `WebSocket` global, no SQLite module and no `crypto.randomUUID`.
*   **Feature level:** the integer in the `/server` reply that says which parts of the contract the server has. Stage 1 needs level 4.
*   **Rate-limit class:** a named request limit in `limits.rate_limits` of the `/server` reply (for example one for sends). Level 5 adds classes.
*   **Sequence number:** the per-room integer that orders a room's events and messages.
*   **Outbox:** the table of the user's queued writes (entries) and the scheduler that sends them in order.
*   **Sync cursor and full resync:** the sync cursor is the token from `GET /sync` that marks how much inbox history the client has seen. A full resync is the server's answer when that cursor is too old: the client rebuilds the inbox from a snapshot and drops every cached message.
*   **Cached range:** the one contiguous run of a room's messages that the cache holds, from `range_start` to `range_end`. A room never has more than one.
*   **Tombstone:** a stored record of a removed room's `version`, so an older update does not bring the room back.
*   **Socket ticket:** the short-lived credential from `POST /socket-ticket` that the socket sends in `Sec-WebSocket-Protocol`.
*   **Live query:** a read of the store that a hook subscribes to. It returns snapshots and is read again when a change notice names its tables or rooms.
*   **Codec:** the pair of functions (`encode`, `decode`) that every message text passes through, so encryption can be added later.
*   **Error catalog and client action:** the server's `errors.json`. It gives each error code a status and an action (such as `retry_backoff` or `fix_request`) that tells the client what to do.
*   **Intent:** a status the user sets on the presence channel, with a version number so two devices can detect a conflict.
*   **Installation id and device id:** `installation_id` is made by the SDK once per install. `device_id` is the id the server assigns when the installation registers (`PUT /devices/current`).
*   **Storage key:** the name of the local database, derived from the server URL and `user` (see Client lifecycle).
*   **Leader tab, follower tabs and bus messages:** on the web one tab holds the socket and runs the outbox; the others read the store. Tabs talk through bus messages on a BroadcastChannel.
*   **Store version:** the one version number, `StoreSchema.version`. Each version declares its upgrade steps (see Store schema, "Upgrades").
*   **Cache group and persistent group:** the two groups of tables in the store (see Store schema). The cache group can be dropped at any time. The persistent group holds what cannot be rebuilt.
*   **Pinned server commit and minimum server commit:** the server commit the SDK is generated from and tested against, and the oldest server commit that has feature level 4.
*   **Private app A, B and C:** three of the maintainer's earlier private chat apps. Parts of their code are rewritten into this repository. They are provenance only.

## The Problem

Every app that uses Narada today implements the client contract itself. The happy path (connect, join, send, render) is a few hundred lines. The hard part is everything that makes a messaging app feel reliable, and each app gets it wrong in its own way:

*   **Sends that survive bad networks.** A send made offline, or one whose response was lost, must be retried with the same `client_message_id` so it lands once. Edits, deletes and reactions on that message must wait for it, in order.
*   **A timeline that never shows a gap or a duplicate.** Live events arrive out of order after a reconnect. The client has to notice a missing sequence number and replay the gap through `/events`. When the gap is too large to replay, it has to reload the newest page.
*   **Recovering from a full resync.** When the server says a sync cursor is too old, the client must drop its cached messages without losing queued writes.
*   **Several tabs on the web.** Two tabs each holding a socket and each flushing the outbox will double-send. One tab has to lead, and the others must hand their writes to it without losing them.
*   **Three runtimes.** The maintainer's own apps run on Expo/React Native, NitroUI and the web. A client written for one does not run on the others: the WebSocket, the storage engine and the React renderer all differ.
*   **Contract drift.** The server's contract grows by feature level. A hand-written client silently falls behind the OpenAPI spec and the error catalog.

The parent design fixed the architecture:

*   phoenix.js under a custom transport, with writes over HTTP and reads over the socket;
*   room timelines that cache a range of messages and replay gaps;
*   an outbox that is a graph of dependent actions, and one transaction per change;
*   a leader tab on the web and a codec boundary;
*   a small public API that hides sequence numbers and cursors.

What it leaves open is everything an implementer would otherwise have to guess:

*   the store schema and the outbox's state machine;
*   the sync algorithm, step by step;
*   the adapter interfaces and their conformance suite;
*   the kit component list;
*   the repository and release setup;
*   how each named correctness check is tested.

## Goals

Each goal is a check that passes or fails.

1.  **The nine correctness checks pass on every runtime.** Each one is an automated test against a real server, on web, React Native (iOS, Android) and NitroUI (iOS, Android), and runs in CI (the CI tiers are under Testing):
    *   **Offline send.** A message sent offline shows as pending, survives an app restart, and lands exactly once when the network returns. A failed send shows as failed until the user retries or discards it.
    *   **Lost response.** A send whose HTTP response is dropped is retried and appears once, on the sender and on every other member.
    *   **Sequence gap.** Events withheld during a disconnect are replayed in order, with no duplicate and no gap in the rendered timeline.
    *   **Large gap.** A gap of more than 1,000 events drops the room's older cached messages, shows the newest page, and loads older history from the server as the user scrolls, with no deleted or edited message showing old content.
    *   **Forced resync.** An expired sync cursor drops every cached message, keeps every queued write, and rebuilds the inbox.
    *   **Dependent writes.** An edit and a reaction made on a message that is still queued apply after its send, in order, and a second edit applies after the first.
    *   **Hidden elsewhere.** A message hidden on device A while device B's sync cursor expires is not shown on B after B resyncs, and stays hidden when a later edit of it arrives live.
    *   **Leader handoff (web).** Closing the leader tab, or killing it during a handoff, moves the socket and the outbox to another tab without losing or repeating a write.
    *   **Upgrade.** After an SDK upgrade that changes the store version, every queued write is kept and lands once; the cache may be rebuilt.
2.  **One conformance suite per adapter interface.** The socket adapter and the store adapter each have one test suite. All three runtimes' adapters pass it. A fourth runtime is added by passing the same suite.
3.  **The public API hides protocol state.** No public type exposes a sequence number, a sync cursor or a revision. The hooks listed in the parent design are the whole hook surface for stage 1, with two changes this document justifies: three added hooks (`useClient`, `useMessage` and `useAttachment`) and the `useInbox({ archived })` signature (see Changes from the parent design). `client.inspect()` is exempt: it is for debugging, and its shape is not a stable API.
4.  **The contract cannot drift silently.** `@narada/protocol` is generated from a pinned copy of the server's `docs/openapi.yaml` (the realtime event schemas are inside it) and error catalog. CI fails when the pinned copy differs from the pinned server commit, and the integration tests run against that commit. A weekly job also compares the pinned copy with the server's `main` and opens an issue when they differ.
5.  **The kits are built only on public API.** Both UI kits and the demo app import only exported symbols of `@narada/react` and `@narada/core`. A lint rule enforces it. Theme tokens reach every component only through `NaradaThemeProvider`, and every screen-level component accepts override slots, so an app can restyle or replace a part without forking.
6.  **Opening a room never waits for the network.** A room the device has seen renders its cached messages from local storage before any request returns, on all three runtimes.
7.  **Unsupported features fail locally.** When `features` lists a feature as absent or off, the SDK returns `not_supported` naming it without making a request, and the kits hide the control that would use it. In stage 1 the only optional feature is attachments.
8.  **Chat in 30 lines.** The smallest web example (`examples/minimal-web`, an inbox and one room from the kit) is at most 30 lines of app code, checked in CI. The count is the non-blank, non-comment lines of the example's app files, imports included, excluding the host's token endpoint.
9.  **The demo runs end to end.** On the web, an iOS simulator and an Android emulator, two demo users can sign in through the demo host, see their inbox, open a direct chat and a group, send text and an image, edit, delete, react, see typing, read receipts and presence, and go offline and back without losing a message.
10. **Stage 1 ships in releasable steps.** Each step is a published `0.x` version that an app can use:
    *   **1a:** protocol, core, web adapter, hooks, web kit, web demo.
    *   **1b:** React Native adapter, native kit, native demo.
    *   **1c:** NitroUI SQLite module, NitroUI adapter, NitroUI example.

    1a does not wait for 1b or 1c, and 1c's NitroUI risk (Open Questions) cannot hold up the other two.

**Mapping to the parent design.**

| Parent goal | Here |
|---|---|
| Goal 1, short integration | Goal 8 |
| Goal 2, named checks | Goal 1: the nine checks, including the parent's "leader crash during handoff" and "hidden on another device" |
| Goal 3, offline first | Goal 6; its pending, sent and failed states are checked by Goal 1 "Offline send" |
| Goal 4, three runtimes | Goals 1, 2 and 10 |
| Goal 5, `server_too_old` and `not_supported` | critical user journey (CUJ) 6 below, tested by the client shell unit tests (see Detailed Implementation Plan); Goal 7 |
| Goal 6, a complete first sync of 1,000 rooms in under 2 s | Sync engine; not yet measured |

## Non-Goals

*   **Push notifications.** Token registration and opening a room from a notification are stage 2a. Stage 1 has no push code in any package.
*   **Voice notes, a media gallery, link previews** (stage 2b), **search across rooms and disappearing messages** (stage 3), **calls** (stage 4).
*   **End-to-end encryption.** Only the codec boundary is kept, so encryption can be added later without changing the store or the kits.
*   **A NitroUI UI kit.** NitroUI gets the core, its adapter and the hooks; the example app shows how to build screens on them.
*   **react-native-web.** The web kit is plain React DOM.
*   **Expo Go.** Native modules need an Expo dev build.
*   **Swift and Kotlin SDKs.**
*   **Client-created rooms and membership changes.** Rooms stay host-controlled through the admin API; the demo host does it.
*   **Delivered receipts for rooms that are not open.** In stage 1 a delivered receipt is sent only for a room whose channel is joined, so "delivered" means "received while the room was open on some tab or screen". Stage 2a revisits it together with push checkpoints.
*   **Any server contract change.** If stage 1 finds one is needed, it goes to the server as its own design and pull request, and stage 1 works around it until then.

## Open Questions

*   **Server releases.** The server repository has no tags yet (the parent's "when is v0.1.0 tagged?" is still open). Until it does, the SDK pins server commits, not tags (see `@narada/protocol`).
*   **The npm scope.** No package named `@narada/*` exists on npm today, but the `narada` organization still has to be registered before the first publish.
*   **NitroUI socket upstream** (from the parent design): [nitro-ui #1253](https://github.com/margelo/nitro-ui/pull/1253) (subprotocols) and [nitro-ui #996](https://github.com/margelo/nitro-ui/pull/996) (close codes). Until both merge, `@narada/nitro` depends on `@narada/nitro-networking`, a fork of `nitro-networking` with both applied, published from `packages/nitro-networking/`. Upstream's license and notices are kept. The fork is retired when upstream merges both.
*   **NitroUI SQLite module** (from the parent design): whether a C++ SQLite module builds and links in `nitro-core` on iOS and Android. It is 1c's first task.

## Critical User Journeys (CUJs)

The parent design's CUJ 1 (Expo setup), 2 (sending with no signal), 3 (cold start after a week), 6 (older server), 7 (leader tab closes) and 8 (NitroUI hooks) are stage 1 journeys. CUJs 1 and 8 now also pass the `user` option to `createClient`. The parent's CUJ 4 and 5 belong to stages 2a and 4. CUJ 3 is restated below for the replay limit, and CUJ 6 for the two-phase start. Two more journeys are specific to stage 1.

### CUJ 3 (restated): Cold start after a week

*   **Given**: A user who has not opened the app for a week, with a cached inbox and cached rooms on the device.
*   **When**: The app calls `start()` with the network available.
*   **Then**: The cached inbox renders before any response. The SDK pages `/sync`. Each room the user opens loads its newest page. If the gap in a room was above 1,000 events, its older cached messages are dropped and load again as the user scrolls.

### CUJ 6 (restated): An older server

*   **Given**: An app whose SDK needs feature level 4, and a server that reports a lower level.
*   **When**: The app calls `start()`.
*   **Then**: `start()` resolves after the local phase. `useConnection()` shows `blocked` with reason `server_too_old`, carrying `required` and `actual`. The outbox is kept, and cached rooms still render.

### CUJ 9: An SDK upgrade with messages still queued

*   **Given**: A user on demo app version N with two sends queued offline and a cached inbox.
*   **When**: The app updates to version N+1, whose SDK changes the store version, and opens with the network back.
*   **Then**: The inbox renders from the network (the cache was rebuilt), both queued sends are still shown as pending, and each lands once.

### CUJ 10: A developer restyles the kit

*   **Given**: An Expo app using `@narada/ui-native`.
*   **When**: The developer passes theme tokens (colors, radii, fonts, spacing) and replaces the message bubble through an override slot with their own component.
*   **Then**: Every screen uses the new tokens; the custom bubble receives the same props as the built-in one (message, grouping position, status, retry), and grouping, scrolling, the composer and offline state keep working without a fork.

## Technical Plan (Architecture)

### How it fits together

```text
  app code ──► @narada/ui-native | @narada/ui-web | NitroUI screens (app's own)
                  │ (public API only, enforced by lint)
                  ▼
  @narada/react   NaradaProvider · hooks over useSyncExternalStore
                  │
                  ▼
  @narada/core ┌───────────────────────────────────────────────────────────┐
               │ Client ── Http (fetch, token, error → action)             │
               │   │                                                       │
               │   ├── Connection (phoenix.js Socket, ticket per connect)  │
               │   │      └── ChannelSet (inbox, open rooms, presence)     │
               │   ├── SyncEngine (inbox: /sync pages, tombstones)         │
               │   ├── Timelines (per room: cursor, cached range, replay)  │
               │   ├── Outbox (graph of entries, scheduler, uploads)       │
               │   ├── Codec (text in / text out)                          │
               │   └── Live queries (snapshots for the hooks) + Inspector  │
               └─────────────────────┬─────────────────────────────────────┘
                                     │ RuntimeAdapter
               ┌─────────────────────┼──────────────────────┐
           @narada/web       @narada/react-native     @narada/nitro
           browser WebSocket React Native WebSocket   @narada/nitro-networking
           Dexie/IndexedDB   expo-sqlite              NitroUI SQLite module (new)
           Web Locks +       AppState                 NitroUI app state
           BroadcastChannel
```

Data flows one way. The network writes into the store; the store notifies live queries; hooks re-render from snapshots. User actions write to the outbox table in the store first and render from there, so nothing the user did lives only in memory.

### Repository and tooling

A new repository, `narada-client`, with a pnpm workspace. Every package and app in it, the demo apps included, is Apache-2.0.

```text
packages/
  protocol/        generated types + pinned server contract
  core/            the client; depends only on phoenix.js and @narada/protocol
  web/  react-native/  nitro/      runtime adapters
  nitro-networking/                fork of nitro-networking with #1253 and #996 (@narada/nitro-networking)
  react/           provider + hooks
  ui-native/  ui-web/              UI kits
  adapter-tests/   conformance suites for socket and store adapters (published)
  scenarios/       the correctness checks, written once against the public API
  test-proxy/      fault-injecting proxy for HTTP and WebSocket (private)
apps/
  demo-host/  demo-web/  demo-native/   (demo-native has a "scenarios" build variant)
examples/
  minimal-web/  nitro/
tools/
  server/          Compose override and seed script for the pinned server commit
```

*   TypeScript in strict mode; each package builds ESM with type declarations through tsdown. No CommonJS build: Metro, Vite and NitroUI's bundler all read ESM.
*   Vitest for unit tests, Playwright for browser tests (Chromium, Firefox and WebKit in CI), Maestro for the native demo flows.
*   Changesets for versions. All `@narada/*` packages are one fixed version group, so an app never mixes versions. Before 1.0, a minor bump can break; a patch cannot.
*   Publishing from CI only, with npm provenance.
*   Lint: ESLint with `no-restricted-imports` so `core` and `react` cannot import `react-native`, `react-dom` or any adapter, and the kits and demos can import only the package entry points (not `@narada/core/src/...`).
*   Renovate, a bot that opens pull requests for dependency updates, keeps dependencies current. A pull request that bumps a dependency runs the full pull request CI tier (see Testing).
*   Hygiene checks run in CI: `check-hygiene` is the server repository's script that scans the tree for content that must not be published; gitleaks scans for secrets; a denylist check fails on any term from a list kept as a CI secret.

### `@narada/protocol`: the contract, generated

*   `packages/protocol/server/` holds a pinned copy of the server's `docs/openapi.yaml` and `docs/protocol/errors.json` (the files that feed generation; the realtime event schemas are in the OpenAPI file), plus `server-version.json` (the pinned server commit SHA, its feature level, and the minimum server commit). Commits, not tags, because the server repository has no release tags yet.
*   `openapi-typescript` generates the request and response types. A small generator turns `errors.json` into a typed code list with each code's status and client action, and the `RoomEvent` union from the OpenAPI schemas.
*   `pnpm protocol:update <commit>` refreshes the pin from the server repository. A CI job fetches the server at the pinned server commit and fails if the copies differ or the generated files are stale.
*   A weekly CI job compares the pinned copies with the server's `main` and opens an issue when they differ, so the pin does not fall far behind.
*   The core's minimum feature level is a constant here (4), checked against `server-version.json`.
*   Feature level 5 changes no SDK behavior except that `limits.rate_limits` has more keys. The SDK parses limits tolerantly, and `rate_limited` is handled through the error catalog.

### Runtime adapter interface

The core sees each platform only through this interface. Everything else is plain TypeScript.

```ts
interface RuntimeAdapter {
  name: string;
  fetch: typeof fetch;
  WebSocket: WebSocketLike;              // class with (url, protocols), browser-style events
  openStore(name: string, schema: StoreSchema): Promise<Store>;   // name is the storage key
  probeStore(name: string): Promise<{ version: number; outboxCount: number } | null>;  // null when no store exists
  deleteStore(name: string): Promise<void>;
  randomUUID(): string;
  appState: Subscribable<"active" | "background">;
  tabs?: TabCoordinator;                 // web only: leader lock + broadcast
  files: FileAccess;                     // keep a picked file until its send finishes
  upload(target: { url: string; headers: Record<string, string> }, body: UploadBody,
         onProgress: (sent: number, total: number) => void): Promise<{ status: number }>;
  clearMediaCache?(): Promise<void>;     // native: clears the kit's image disk cache on logout
  backgroundSocketCloseMs?: number;      // React Native and NitroUI set 30000; the web omits it
  now?(): number;                        // clock override for tests
}
```

```ts
interface Subscribable<T> { get(): T; subscribe(cb: () => void): () => void }

interface FileAccess {
  keep(file: PickedFile, opId: string): Promise<KeptFile>;
  open(kept: KeptFile): Promise<UploadBody>;
  hash(kept: KeptFile): Promise<{ sha256: string; md5: string }>;
  remove(kept: KeptFile): Promise<void>;
}

interface PickedFile {
  name: string;
  type: string;
  size: number;
  uri?: string;                  // native
  blob?: Blob;                   // web
}

interface TabCoordinator {
  singleTab: boolean;
  runAsLeader(fn: () => Promise<void>): void;
  post(msg: TabMessage): void;
  subscribe(fn: (msg: TabMessage) => void): () => void;
}
```

`KeptFile` and `UploadBody` are opaque to the core; each adapter defines them (a stored Blob on the web, a path in app storage on native). `TabMessage` is the message set listed under "Bus messages".

#### Socket

`WebSocketLike` is the browser shape phoenix.js expects: `onopen`, `onmessage`, `onclose({code, reason, wasClean})`, `onerror`, `readyState`, `send(string)`, `close(code?)`. The core passes it to phoenix.js as `transport`, so phoenix.js never looks for a global. Adapter rules, all checked by the conformance suite:

*   pass `protocols` through, so the ticket reaches the server in `Sec-WebSocket-Protocol`;
*   report the real close code. The `@narada/nitro-networking` fork includes [nitro-ui #996](https://github.com/margelo/nitro-ui/pull/996), so every adapter reports it. The 1006 fallback (for a close the client did not start) exists only for an adapter that cannot see the code;
*   drop binary frames (Narada sends none).

The core treats every close it did not ask for the same way. phoenix.js does not reconnect after 1000, which is one reason the core owns the reconnect.

#### Other adapter fields

*   `appState`: the web derives it from `visibilitychange`, React Native from `AppState`, NitroUI from its lifecycle module.
*   `randomUUID`: the web uses `crypto.randomUUID`, React Native `randomUUID` from `expo-crypto`, NitroUI a function in its native module that reads the platform's secure random source (`SecRandomCopyBytes` on iOS, `getrandom` on Android).
*   `upload`: the web uses `XMLHttpRequest`, React Native `expo-file-system`'s upload task, and NitroUI `fetch` (progress jumps from 0 to 1). The outbox's uploads call it.
*   `files.hash(kept)` returns both checksums that `UploadFile` requires. The web computes them in a Worker. React Native takes MD5 from `expo-file-system` and computes SHA-256 in chunks of 256 KB with a yield between chunks. NitroUI computes both in its native module. Hashing never blocks the JS thread for more than one frame at a time.
*   `files.keep` stores the copy where the platform will not purge it: a Blob on the web (the core stores it in `outbox_files`); on native, a file under the app's documents directory (`narada-outbox/`), deleted when its send finishes.

#### Store

A small transactional record store. The core declares the tables and indexes in a `StoreSchema` with one version number; each adapter maps them to its engine. The interface is the intersection of what IndexedDB and SQLite do well:

```ts
interface Store {
  read<T>(tables: TableName[], fn: (tx: ReadTx) => Promise<T>): Promise<T>;
  write<T>(tables: TableName[], fn: (tx: WriteTx) => Promise<T>): Promise<T>;
  close(): Promise<void>;
  destroy(): Promise<void>;
}
// ReadTx: get(table, key), getAll(table, index, range, {limit, reverse}), count(table, index?, range?)
// WriteTx: ReadTx + put(table, row), delete(table, key), deleteRange(table, index, range), clear(table)
```

```ts
type KeyPart = string | number;          // strings are ASCII; numbers are finite (-0 is stored as 0)
type Key = KeyPart | KeyPart[];          // arrays are flat
type KeyPath = string | string[];        // dotted paths into the row, e.g. "local.archived_key"; an array is a compound key
interface KeyRange { lower?: Key; upper?: Key; lowerOpen?: boolean; upperOpen?: boolean; prefix?: KeyPart[] }
interface TableDef { key: KeyPath; indexes?: Record<string, KeyPath> }
interface VersionDef {
  version: number;
  tables: Record<TableName, TableDef>;   // the full table map at this version
  steps?: UpgradeSteps;                  // run when upgrading to this version
}
interface StoreSchema { version: number; history: VersionDef[] }   // version = last entry's version
interface UpgradeSteps {
  clearCache?: boolean;                  // empty the cache group
  outbox?: (row: OutboxEntry) => OutboxEntry;   // optional row transform
}
```

*   A `write` either commits everything or nothing. If `fn` throws, nothing is written.
*   Keys and index values are ASCII strings, finite numbers, or flat arrays of them. The core normalizes `-0` to `0`. They are compared the IndexedDB way, so `[roomId, sequence]` sorts the same on every engine.
*   **`prefix`** in a `KeyRange` matches every key that starts with those parts.
*   **Missing index values.** A row whose index value is missing, `null` or not a valid key is left out of that index on every engine (IndexedDB does this natively; SQL stores NULL in the column and range queries exclude NULL).
*   **Fetch first, then write.** `fn` must not await anything but the transaction. IndexedDB commits a transaction as soon as it has no pending request, so awaiting anything else (a fetch, a timer) lets it commit early and the later writes in `fn` fail. The core therefore always fetches first, then writes. The rule can only fail on IndexedDB: SQLite holds its lock across awaits. The core obeys it everywhere because core tests run on Dexie.
*   **Upgrades run in `openStore`.** When `StoreSchema.version` is higher than the stored one, the adapter runs the steps of each later version in order, in its engine's upgrade path (see "Upgrades"). Nothing else reads the store until they finish. A stored `StoreSchema.version` higher than the code's (Dexie `VersionError`, SQLite `user_version` higher) maps to `store_too_new` in every adapter, except in the rollback case under "Upgrades".
*   **Web:** Dexie over IndexedDB; the database is named by the storage key (see Client lifecycle). The adapter calls `navigator.storage.persist()` at start and reports the result in `inspect()`. A `QuotaExceededError` while keeping a file rejects the send at once with the SDK error `storage_full`.
*   **React Native:** `expo-sqlite`, one file named by the storage key. Each table is a SQLite table with the key and index columns plus a JSON `row` column. `write` is `BEGIN IMMEDIATE ... COMMIT`. An app can pass a SQLCipher key; the adapter forwards it to `expo-sqlite`.
*   **NitroUI:** the same SQL mapping on the new NitroUI SQLite module (1c). The native module exposes `begin()`, `commit()` and `rollback()`; the JS adapter wraps the async `fn` in try/catch.
*   **One connection, one queue.** Every SQLite adapter uses one connection and one async queue: every `read` and `write` waits its turn, so a read never runs inside an open write. The store suite asserts that a reader never sees uncommitted rows.
*   **SQL key encoding.** SQL adapters store keys in an order-preserving text encoding that sorts like IndexedDB; keys are ASCII strings, finite numbers or flat arrays of them; the store suite checks ordering and round trip.

#### Tabs (web only)

`TabCoordinator` (declared above) wraps Web Locks and BroadcastChannel: `runAsLeader(fn)`, `post(msg)`, `subscribe(fn)`. If Web Locks or BroadcastChannel is missing, the adapter reports `singleTab: true` and the core logs a warning once. The messages are listed under "Bus messages".

### Store schema

One database per storage key (server URL and user, see Client lifecycle), with two groups of tables. Both groups live in the same database so that one transaction can cover a message and its outbox entry (IndexedDB cannot span databases).

| Table | Key | Indexes | Holds |
|---|---|---|---|
| `meta` | name | | cache group: sync cursor, `server` (the last `/server` reply); persistent group: `installation_id`, `device_id`, `user_id`, `schema_version` |
| `rooms` | `room_id` | `[archived_key, activity_key]` | `server` (the `Room` object, with its `version`) and `local` (`cursor`, `range_start`, `range_end`, read watermarks, derived index columns) |
| `tombstones` | `room_id` | | `version` of removed rooms |
| `messages` | `[room_id, sequence]` | `id`, `[room_id, sender_id, client_message_id]` | the message, with its reactions and receipts as applied |
| `hidden_messages` | `[room_id, message_id]` | | messages this user hid, from any device |
| `outbox` | `op_id` | `[status, next_attempt_at]`, `[room_id, created_at]`, `target_key` | outbox entries (see Outbox) |
| `outbox_files` | `file_id` | `op_id` | the file kept for a queued send, its hashes and, once completed, its upload id (see Outbox, "Attachments") |

*   **Replacing a room replaces only `server`.** The `local` part is never overwritten by a sync reply. The full-resync drop also clears each room's `cursor`, `range_start` and `range_end`, so the next open follows the first-open path.
*   **Index columns are derived.** Booleans and objects are never index keys. In `local`: `archived_key` (0 or 1) and `activity_key` (`last_message_at`, or `""`). In `outbox`: `target_key`, the target `message_id` or `"op:" + send_op_id`.
*   **Cache group:** `rooms`, `tombstones`, `messages`, and the `meta` keys for the sync cursor and the `server` reply. It can be dropped at any time; the next sync rebuilds it. Members are read from the stored `Room` (its `members` array), which `inbox.updated` replaces on every membership change, so there is no separate members table to keep in step.
*   **Persistent group:** `outbox`, `outbox_files`, `hidden_messages`, and the `meta` keys `installation_id`, `device_id`, `user_id` and `schema_version`. It is dropped only on logout or device revocation. `hidden_messages` is persistent because a full resync's snapshot has `message_hides: []` and could not rebuild it.
*   **Pending messages are outbox rows, not message rows.** A queued send has no sequence number yet. The room view merges the room's pending sends after its cached messages, keyed by `client_message_id`.
    *   When the send completes (its HTTP response, or the live `message.created` with that `client_message_id` from the user's own `sender_id`, whichever comes first), one transaction writes the message row and marks the entry `done`.
    *   The room view shows stored messages only up to `range_end`, which is the cursor. A `done` send therefore stays in the pending merge until the room's cursor reaches its sequence number. Then its entry is deleted. The bubble never shows twice and never disappears.

#### Upgrades

`StoreSchema.version` is the only version number. The engine stores it (Dexie version, SQLite `user_version`). Each version declares its steps:

*   structure changes (tables and indexes added or dropped), which are the difference between the `tables` maps of consecutive versions;
*   an optional `clearCache`, which empties the cache group so the next sync rebuilds it;
*   optional outbox row transforms, which rewrite stored outbox entries and payloads.

An upgrade from version N to version M runs the steps of versions N+1 to M in order. This is Dexie's `version(n).upgrade()` model; SQL adapters run the same steps in one transaction. Rows not named by a step are kept.

*   Every layout change is a new store version, so every older tab gets `versionchange` and moves to `reload` (see Client lifecycle).
*   Each outbox row transform has a test that starts from a stored fixture of the previous version (Goal 1, "Upgrade"). Outbox indexes only change through the `tables` map of a new version.
*   **Rollback.** When older code meets a store with a higher store version, it reads the stored version and the `outbox` row count through the adapter's `probeStore(name)`, without opening the store for upgrade. With zero rows it deletes the database (`deleteStore(name)`) and recreates it (only the cache is lost). Otherwise it fails with `store_too_new`. To keep this rare, outbox payload changes are additive where possible, and unknown fields are kept when rows are rewritten. The trade-off is in Risks.

### Client lifecycle

**Identity comes before the network.** `createClient` takes `user`, the host's subject (the same value as the JWT `sub`), so the SDK can open the right store before any request.

*   The storage key is `"narada1-"` plus the first 32 hex characters of the SHA-256 of `normalizedServerUrl + "\n" + user`. The URL is normalized to lowercase scheme and host with no trailing slash.
*   The core ships a small pure-JS SHA-256, because Hermes (React Native's JavaScript engine) and NitroUI have no `crypto.subtle`.
*   The database name is the key, the Web Lock is `<key>:leader` and the BroadcastChannel is `<key>:bus`.
*   `meta.user_id` (the Narada user id) is stored from the first ticket reply. If a later ticket reply has a different `user_id` (the server's database was reset), the SDK updates `meta.user_id` and logs it. `sync_cursor_expired` and the outbox's catalog handling do the rest.
*   **Identity check on every token.** The SDK decodes the payload of each JWT that `getToken` returns (no signature check, only the `sub` claim) and compares it with `options.user`. A mismatch stops the outbox and the socket and sets `signed_out` with reason `user_mismatch`. Nothing is deleted.

`start()` runs in two phases:

```text
createClient (no I/O) → start():
  Local phase (no network; start() resolves here)
    1. compute the storage key; open the store; run the upgrade steps
    2. read meta
    3. start live queries; accept outbox writes (cached rooms and messages render)
  Network phase (in the background; retried with the connection backoff)
    4. GET /server → limits and features (until it answers, they come from meta.server)
    5. PUT /devices/current {installation_id, platform}   when meta.device_id is missing, and once
       when the ticket call returns device_revoked (a 200 writes the returned id to meta.device_id
       and the ticket call is retried once; a second device_revoked runs the wipe)
    6. POST /socket-ticket {device_id}; store the reply's user_id
    7. Outbox scheduler starts   (on the web: only in the leader tab)
    8. Connection.connect() → join inbox → SyncEngine.run()
```

*   **The scheduler starts after the ticket call (step 6), not after the socket opens.** The ticket call is an HTTP call, so sends go out even when a proxy refuses WebSocket upgrades. The ticket call also records the user id.
*   **Without a cached `/server` reply** (first run, offline), pre-send limit checks are skipped, attachments are accepted, and the server's own errors apply. A live `feature_level` below 4 sets state `blocked` with `server_too_old`; the outbox is kept.
*   The `installation_id` is made once and kept in the persistent group.

| State | Meaning | Next |
|---|---|---|
| `starting` | local phase | `connecting` when the local phase ends |
| `connecting` | network phase, no open socket | `online` when the socket is open, the inbox channel is joined and the sync engine has started; `offline` when an attempt fails |
| `online` | socket open and inbox channel joined | `offline` when the socket closes |
| `offline` | waiting between attempts | `connecting` when the backoff timer ends |
| `stopped` | `stop()` was called | `starting` when the app calls `start()` again |
| `signed_out` | reasons `unauthorized`, `device_revoked`, `user_mismatch`, `logged_out` | the app calls `start()` again, for example after a new sign-in |
| `blocked` | reasons `account_suspended`, `server_too_old` | the app calls `start()` again |
| `reload` | reason `versionchange`: a newer SDK in another tab changed the store version, or a bus message had a higher `v` (see Bus messages) | only by reloading the page |

*   The app passes `getToken({ forceRefresh })`. The SDK keeps the token in memory only. Token handling and refresh are described under "HTTP, errors and logging".
*   On `unauthorized` the SDK calls `getToken({ forceRefresh: true })` once and retries. A second `unauthorized` sets the state to `signed_out`, pauses the outbox and stops the socket; the app must call `start()` again. The outbox pause resumes on the first successful call after `start()` has obtained a token. This is the only rule that pauses and resumes the outbox for `reauthenticate`.
*   `account_suspended` (from any call, including the ticket) is final: state becomes `blocked`, and nothing reconnects.
*   **`device_revoked`** is handled before the catalog lookup. The catalog's action is `reauthenticate` with a new installation, but a revoked device was usually signed out on purpose, so the SDK never re-registers on its own without checking.
    *   When the ticket call returns `device_revoked`, the SDK first sends `PUT /devices/current` with the same `installation_id`.
    *   If that PUT also returns `device_revoked`, revocation is proven. The SDK stops, discards queued writes (they belong to a signed-out device), deletes local data, and sets the state to `signed_out` with reason `device_revoked`. The next sign-in creates a new `installation_id`.
    *   Otherwise the PUT returns a device, and the client continues with the new `device_id`.
*   `stop()` closes the socket, pauses the outbox and sets state `stopped`.
*   **`logout()`** tries `DELETE /devices/current` (body `installation_id`) with a 5 s timeout. Whatever happens, it then broadcasts the `logout` bus message and closes the store in every tab.
    *   It clears every table in one transaction, then deletes the database with the adapter's `deleteStore(name)` (`deleteDatabase` on the web, the file on native). On native it also calls the adapter's `clearMediaCache()`, which the React Native adapter implements with `expo-image`'s `Image.clearDiskCache()` (see Showing attachments).
    *   If the web deletion is blocked, it writes a pending-wipe flag in `localStorage` under the storage key and finishes the wipe on the next start.
    *   It sets `signed_out` with reason `logged_out`.
    *   If the revoke failed, the device stays registered on the server. Queued writes are discarded.
    *   It resolves `{ revoked, wiped, discardedWrites }`: whether the revoke worked, whether the local data is gone, and the number of discarded writes.

### HTTP, errors and logging

*   **Fetch wrapper.** All calls go through `adapter.fetch` in `Http`. It adds the bearer token, parses the reply and turns an error reply into a `NaradaError` (`code`, `action`, `status`, `details`).
*   **Token handling.** The token comes from the app's `getToken` and lives in memory only. Refresh is single-flight per client (on the web, per tab): concurrent callers share one promise. If `getToken` throws or rejects, the call is treated as a network error (backoff, state `offline`). On the web the leader tab runs the socket and the outbox; followers make only read-only HTTP calls of their own (see Web: leader tab).
*   **Error object.** The error body supplies `code` and `details`; the action comes from the catalog.
*   **Catalog fallback.** A code missing from the catalog falls back by HTTP status, as [`errors.md`](../protocol/errors.md) says.
*   **Rate limits and waits.** `Retry-After` (a response header) is used by the `retry_backoff` rule. `details.retry_after` (a field in the error body) is used by the `retry_after` rule.
*   **Logger.** Every message goes through one redactor that removes message bodies, `custom`, file names, tokens and tickets. `logLevel` defaults to `warn`; `logger` replaces the default console output.

### Connection

*   phoenix.js `Socket` with `transport: adapter.WebSocket` and `vsn: "2.0.0"`.
*   **The ticket is fetched before `connect()`.** phoenix.js 1.8 calls `authToken()` **synchronously** inside `connect()`, so an async function would send the text of a Promise. The core therefore fetches the ticket first (`POST /socket-ticket`, sending `{device_id}` from `meta`), stores it, and only then calls `connect()` to the ticket's `socket_url` with `authToken: () => currentTicket`.
*   **Base64.** phoenix.js encodes the token with `btoa`. A ticket is a Phoenix token (URL-safe characters and dots), so `btoa` produces the same text as base64url, and the server, which decodes with `Base.decode64(padding: false)`, accepts it. The socket suite checks this with a real ticket.
*   The reply's `user_id` is stored in `meta.user_id` (Client lifecycle).
*   **Reconnect.** phoenix.js's own reconnect is turned off (`reconnectAfterMs` returns a delay longer than any session, and the core calls `disconnect()` on every close it didn't ask for). The core reconnects on its own timer: 1 s doubling to 30 s, with full jitter (each delay is a random value between 0 and the current backoff). It fetches a new ticket each time, and that call's error decides whether to keep trying. The backoff resets after a connection has stayed open for 30 s.
*   **Close 1009** (frame too large) indicates an SDK bug, since the core checks frame size before sending. The socket reconnects, but the frame that caused it is not resent. Only `typing`, `receipt:delivered` and presence events go over the socket, and the core checks their size against `socket_max_frame_bytes` before sending.
*   **App state.** In the background the client sends `activity:set idle` on the presence channel. The React Native and NitroUI adapters close the socket after 30 s in the background and reconnect when the app returns to the foreground (recovery runs as after any reconnect); the web keeps it.
*   **Channels.**
    *   The inbox channel (`inbox:`) is always joined.
    *   The presence channel (`presence:`) is always joined (with `activity`), so background idle reporting works without a mounted `usePresence`.
    *   A room channel (`room:`) is joined while at least one view of the room is mounted, and left 10 s after the last one unmounts.
    *   The set is capped at `socket_max_channels − 2` (inbox and presence). Beyond the cap, a view shows cached data; it waits in a list ordered by most recently mounted and gets the next slot freed by a left channel.
    *   `room_not_found` or `forbidden` on a room join: the room is treated as removed (tombstone at its stored version; messages deleted and the range cleared), and its views show `gone`.

### Sync engine (the inbox)

Runs after every connect, after `sync_cursor_expired`, and when the app returns to the foreground if the socket was down:

1.  Join the inbox channel (live `inbox.updated` and `inbox.removed` apply from now on).
2.  Page `GET /sync` from `meta.sync_cursor` (none on first run) until `has_more` is false.
3.  Apply each page in one transaction: rooms as replacements when `version ≥ stored`, removals as tombstones, and each `message_hides` entry added to `hidden_messages` with its cached message row deleted. Live pushes use the same version rule, so the order between live and paged updates doesn't matter. A live `inbox.updated` with reason `message.hidden` is applied the same way. Tombstone rules:
    *   an `inbox.updated`, or a sync room, whose `version` is not greater than the room's tombstone is ignored;
    *   an `inbox.removed` or a removal deletes the room's messages, clears its range and writes the tombstone;
    *   a tombstone is deleted when a newer version of the room is stored.
4.  After the last page of a `full_resync`, delete rooms the snapshot didn't list, without a tombstone; the immediate incremental `/sync` of step 5 brings back any room that is still live. **Drop every room's cached messages and range** and clear each room's `cursor`. This is kept on purpose, from the parent design: hides and deletes made while away must not show, and the client has no way to tell which cached rows are stale. The cost is that rooms reload from the network after a long absence (see Risks). The persistent group, `hidden_messages` included, is untouched. A snapshot's page cursors and the set of listed room ids live in memory only, so a restart starts the snapshot again; after the last page, rooms missing from the set are deleted (no tombstones) and the final cursor is saved, in one transaction.
5.  Save `next_cursor` and run one incremental `/sync` from it at once, so changes made while the snapshot was paging are applied.
6.  Each room with a mounted view rejoins if needed and runs `catchUp(room)` (Timelines).

`sync_cursor_expired` clears the cursor and starts again at step 2. The parent's Goal 6 asks for a complete first sync of 1,000 rooms in under 2 s. This is not yet measured; the cold-start scenario will measure it. The inbox renders after the first page and fills in as pages arrive.

### Timelines (one per room)

State per room: `cursor` (highest sequence number applied), `range_start` and `range_end` (the one cached range, stored in `rooms.local`; both are null when the room has none) and a live buffer. Live events, the buffer, gap replay and the two replay errors follow [`realtime.md`](../protocol/realtime.md) ("Ordering, gaps and replay"): buffer at most 500 events for 500 ms, then page `/events` from the cursor. A full 500-event buffer starts replay at once. Each applied event or replay page is one transaction. What the SDK adds is below.

*   **One cached range per room.** The cache holds one contiguous range of a room's messages, `[range_start, range_end]` in sequence numbers, so a room never has holes. When the SDK cannot replay a gap, it drops the room's cached messages instead of leaving a hole (see Changes from the parent design).
*   **First-open path (opening a room with no cache, or after a reset):** join the room channel first, then fetch the newest history page (`GET /history`, `limit` 50). The cursor is the join reply's `high_water_sequence`, raised to the newest event the room has applied since that join: after a full resync drops the cache of a room that kept receiving events, those events are not coming again, and the page fetched now already shows them. Live events buffered meanwhile then apply on top. The page is stored as the room's range: `range_start` is its oldest message's `sequence`, `range_end` is the cursor at that moment.
*   **`catchUp(room)`** is the one function that runs after every room join, including after reconnects and after a full resync. With no range it takes the first-open path. Otherwise the gap is the join reply's `high_water_sequence` minus the cursor, counted in events.
    *   A gap of at most 1,000 events is replayed through `/events`.
    *   A larger gap drops the room's cached messages and clears its range (the same rule as a full resync, for one room), then takes the first-open path for the newest page.
    *   Why 1,000 and not the parent's one page: replaying up to 1,000 events (10 `/events` pages) keeps the cache after a short absence in a busy room. Above that, a reload costs less than replay.
    *   After a large gap, older messages are not available offline until the user scrolls to load them (see Risks).
*   **`loadOlder`.** `useMessages().loadOlder()` pages `GET /history?before_sequence=<range_start>`, stores the page and lowers `range_start` to the page's oldest sequence number. `hasOlder` stays true until a page reports there is no more.
*   **The range while events apply:** applying event N = cursor + 1 sets `range_end` to N. A `message.created` always lands in the range. An event for a message below `range_start` only advances the cursor. `event_floor_sequence` from the join reply is not used in stage 1; a `cursor_below_floor` reply covers it.
*   **`cursor_below_floor` and `cursor_after_high_water`** differ deliberately from the protocol's advice. On `cursor_below_floor` the SDK does not replay from `details.floor_sequence`: it drops the room's cached messages and range and reopens the room (first-open path), which leaves older history to `loadOlder`. `cursor_after_high_water` does the same. The reason: replaying from the floor can mean thousands of events, while reopening loads one page.
*   **Applying events** (`message.*`, `reaction.*`, `attachment.*`, `membership.*`, `room.updated`) updates the message rows and the stored `Room` (members, name, `policy.frozen`, `policy.send_until`); an unknown event type only advances the cursor. Applying is idempotent: a message event applies only when its `revision` is newer than the stored row, `reaction.added` and `reaction.removed` are set operations, `attachment.attached` appends the ids it names that the list does not have yet, and `attachment.deleted` removes one. `attachment.attached` carries only the newly attached ids, without file details, so an appended entry holds its id alone: `GET /attachments/{attachment_id}/download` returns the details, and a later copy of the message with the same `revision` fills them in (attaching files does not change the revision).
*   **Which events insert a row.** Only a live `message.created`, the messages of history and replay pages, and a send's own completion insert message rows. `message.edited`, `message.deleted`, `reaction.*` and `attachment.*` only update a row that already exists and never insert one. A message dropped by the full-resync drop therefore does not return as a bare row when a live edit of it arrives. Unit test: a cached range without message M plus a live edit of M leaves no row.
*   **Hidden messages.** Events for a message in `hidden_messages` are skipped, as the protocol requires. This covers hides made on this device and hides learned through sync. The update-only rule above covers the full-resync case.
*   **Delivered receipts** go out over the socket at most once per room per second, for the newest message received, outside the outbox, and only on a joined room channel. In stage 1 this means "delivered" is "received while the room was open on some tab or screen"; stage 2a revisits it together with push checkpoints (see Risks).

### Outbox

Every write the user makes is an outbox entry, saved before anything is sent.

#### Entry model

```ts
type OutboxEntry = {
  op_id: string;                 // client_message_id for sends, operation_id for edit, delete and
                                 // reaction, a local UUID for the rest
  room_id: string;
  kind: "send" | "edit" | "delete" | "reaction" | "read" | "hide_message"
      | "room_mute" | "room_archive" | "room_hide";
  target?: { message_id?: string; send_op_id?: string };  // a sent message, or a queued send
  target_key?: string;           // index column: the target message_id, or "op:" + send_op_id
  depends_on: string[];          // op_ids that must be done first; one that no longer exists counts as done
  payload: unknown;              // per kind (table below); text already passed through the codec
  status: "queued" | "sending" | "done" | "failed";
  phase?: "uploading";           // set while a send is `sending` and its files upload
  result?: { message_id?: string; revision?: number; sequence?: number };  // set when status is "done"
  attempts: number;              // drives the backoff exponent; shown in the inspector
  server_failures: number;       // consecutive attempts the server answered with a retryable error
  next_attempt_at: number;
  error?: { code: string; action: string; details: unknown };
  created_at: number;
};
```

**Public status.** `queued` and `sending` show as `pending`; `done`, or no entry at all, shows as `sent`; `failed` shows as `failed`. The parent design's `sent` is this document's `done`.

**Payloads** change only through the outbox row transforms of a store version (see Upgrades):

| Kind | Payload |
|---|---|
| `send` | `text`, `type`, `custom`, `reply_to_id`, file ids |
| `edit` | `text` |
| `delete` | none |
| `reaction` | `emoji`, `present` |
| `read` | `message_id` and its `sequence` |
| `hide_message` | none |
| `room_mute`, `room_archive` | boolean |
| `room_hide` | none |

#### Writing an entry

One transaction each:

| User action | Target state | What the outbox does |
|---|---|---|
| send | any | new `send` entry; it has no `depends_on` edge on the room's earlier sends (the scheduler keeps the order) |
| edit | queued send, not yet `sending` | rewrites that send's body; no new entry |
| edit | `sending` send, or sent message | new `edit` entry depending on the send and on any earlier edit of that message |
| delete | queued send | deletes the send and its dependants (they never reach the server) |
| delete | otherwise | new `delete` entry, depending as an edit does; dependent edits are cancelled |
| reaction | any | one entry per (message, emoji); a state equal to the server's cancels it; otherwise the replacement rules below apply |
| mark read | any | one `read` entry per room, latest position wins, never lowered; it stores the message's `sequence` and compares by it; marking a pending message read is skipped |
| hide message | any | one entry per message (a hide can't be undone) |
| mute, archive | any | one entry per (room, kind), latest state wins, by the replacement rules below |
| hide room | any | one entry per room, by the replacement rules below; it depends on the room's earlier unfinished sends |

*   **A failed send offers `retry()` or `discard()` only.** To change it, the user discards it and sends again. `edit()` on a failed send rejects with the SDK error `not_editable`, and the kits don't offer Edit on it.
*   **`remove(key)` on a failed send** is `discard()`. Discarding a send that failed after a 5xx or a lost response can leave a message the server did record; that message then appears as a sent message when it arrives.

**Replacement rules** for the latest-wins kinds (reaction, read, hide message, hide room, mute, archive), by the status of the existing entry:

| Existing entry | What happens |
|---|---|
| `queued` | its payload is replaced in place; a reaction also gets a new `operation_id`, because a changed body under the old id is `operation_conflict` |
| `sending` | a new entry with a fresh id is added and depends on it |
| `failed` | the failed entry is discarded and a new one is created |

Each rule runs inside the write transaction that adds the entry. A send can't be rewritten after the scheduler has marked it `sending`, because both changes go through the same transactions on the `outbox` table.

#### Running entries

**Routes and retry safety.** Each kind is sent with one request:

| Kind | Method and route | Id sent | Retry is safe because |
|---|---|---|---|
| send | `POST /rooms/{room_id}/messages` | `client_message_id` | the server returns the first result |
| edit | `PATCH /rooms/{room_id}/messages/{message_id}` | `operation_id` | the server returns the first result |
| delete | `DELETE /rooms/{room_id}/messages/{message_id}` | `operation_id` | the server returns the first result |
| reaction | `PUT /rooms/{room_id}/messages/{message_id}/reaction` | `operation_id` | the server returns the first result |
| read | `POST /rooms/{room_id}/read` | none | the read position never moves backward |
| hide_message | `POST /rooms/{room_id}/messages/{message_id}/hide` | none | a repeated hide adds nothing |
| room_mute, room_archive | `PATCH /rooms/{room_id}/me` | none | it sets an absolute value, not a toggle |
| room_hide | `POST /rooms/{room_id}/hide` | none | hiding a hidden room changes nothing |

**Scheduler.**

*   It picks entries whose dependencies are done and whose `next_attempt_at` has passed.
*   Send order is enforced only here, not by a `depends_on` edge: one send per room is in flight, oldest first. While the oldest unfinished send waits (`retry_backoff`, `retry_after`, or paused for `reauthenticate`), later sends in the room wait.
*   When a send fails for good (`fix_request`, `give_up`, or the retry limit below), it leaves the line and the next one goes.
*   A send that is still uploading does not hold later sends (see Attachments).
*   Other entries run as soon as they're ready; at most 4 requests are in flight in total.
*   A hide also adds the message to `hidden_messages` at once, in the same transaction as the entry.
*   The result is written in the same transaction as the entry's status change.
*   **Retry limit.** An entry becomes `failed` after 10 consecutive attempts that the server answered with a retryable error (5xx). Network errors, lost responses and `rate_limited` never count. A message queued offline for a week still sends when the network returns.

**Completion of a send.**

*   **Success:** the entry becomes `done` with its `result`. A `done` row is deleted in the same transaction as soon as no `queued`, `sending` or `failed` entry lists it in `depends_on`. A `done` send is deleted only when, in addition, the room's cursor has reached its sequence number (see Store schema). Dependants read the `message_id` and `revision` they need from the result. An edit uses the latest `revision` it knows as `expected_revision`.
*   **Two completions for a send:** its HTTP response, or the live `message.created` with its `client_message_id` and a `sender_id` equal to `meta.user_id`. Whichever arrives first writes the message row and marks the send `done` with its result; the second is a no-op, because message rows apply only a newer `revision`.
*   On start, entries left in `sending` by a crash or a closed tab go back to `queued`.
*   `failed` entries stay until the user retries (`retry()` resets `attempts`, `server_failures` and status) or discards them.

#### Errors

Each error maps to the catalog's action:

| Action | Outbox behavior |
|---|---|
| `retry_backoff` | retry with full jitter (each delay a random value between 0 and the current backoff), from 1 s doubling to 5 min; honor `Retry-After`; keeps the room's send order |
| `retry_after` | retry after `details.retry_after` |
| `reauthenticate` | forced token refresh, then the pause and resume rule under Client lifecycle |
| `refetch` | per code, below; nothing fetches |
| `resync` | run the sync engine, then retry |
| `fix_request`, `give_up` | mark failed; dependants fail with `dependency_failed`; later sends in the room continue |

*   **`refetch` per code.** The contract has no single-message GET, so nothing fetches.
    *   `stale_revision`: retry once with `details.current_revision`; a second `stale_revision` marks the entry failed. Retrying with the current revision is last-writer-wins among the user's own devices.
    *   `message_deleted` on an edit, delete, reaction or `hide_message`: the entry is `done` with nothing to apply. A delete of a deleted message has succeeded in effect; an edit or reaction is dropped and logged.
    *   `upload_invalid_state` on a send: the file's upload starts over under the one upload rule (see Attachments).
*   A network error or a lost response is `retry_backoff` (it does not count toward the retry limit). An outbox call (and an upload's allocate and complete calls) unanswered after 30 s counts as a lost response, so a request the browser never settles can't hold its room's line. Retrying is safe for the reasons in the route table. A code missing from the catalog falls back by HTTP status (see HTTP, errors and logging).

#### Attachments

When the user sends, the picked file is kept: on the web its Blob is stored in `outbox_files` (IndexedDB stores Blobs; where it refuses them, as WebKit does in private browsing, the web adapter keeps the file's bytes and content type instead, found by one probe write, and every reader turns them back into a Blob), and on native `FileAccess` copies it into app storage (see Other adapter fields), because picker paths point into caches the system can purge. The copy is deleted when the entry finishes or is discarded. The send entry owns its `outbox_files` rows. A row keeps only the kept file reference, the file's hashes (SHA-256 and MD5, both required by `UploadFile`) and, once the complete call is done, the upload id.

*   **Hashing.** The core calls `FileAccess.hash` once per file, before the first allocation, and stores the result with the kept file (see Other adapter fields).
*   **One upload rule.** Any upload failure (an expired URL, a storage 403 or `upload_invalid_state`) and any restart while a file is uploading start that file over from the kept copy: allocate, PUT, complete. No session, URL or progress is stored between attempts. Only if the kept copy is gone (the user cleared app data) does the send fail with `attachment_missing`. A restart caused by a server-answered error (`upload_invalid_state`, a storage 403 or 5xx) counts toward the send's limit of 10 server failures (see Running entries), so a file can't restart forever; network errors don't count.
*   **Allocation.** One allocate call (`POST /rooms/{room_id}/uploads`) covers all of a send's files (1 to 10).
*   **Completion.** The send then carries the verified upload ids in one call (feature level 2).
*   **Concurrency.** At most 2 files upload at once.
*   **Order.** While a send uploads, its status is `sending` with `phase: "uploading"`. Send order is kept at the final `POST /messages`, but a send that is still uploading does not hold later sends: they go first, and the attachment send takes its server position when its upload finishes. The sender sees it move to its new place. This is a deliberate trade-off (see Risks).
*   **Deleting during upload.** Deleting a send that is still uploading cancels the upload and removes the entry. The final POST never ran.
*   **Unsupported features.** When `features.attachments` is absent or off, `send` with attachments returns `not_supported` without writing an entry, and the kits hide the attach control (Goal 7).
*   **Storage full.** If keeping the file fails because storage is full, the send is rejected at once with `storage_full`.

#### Limits

Body length, `custom` size, attachment count and sizes, and `upload_allowed_types` are checked against the `/server` limits when the user sends, so an oversized message fails at once with `limit_exceeded` instead of in the queue. The body limit counts Unicode code points of the text after `encode`. With no cached `/server` reply the checks are skipped (see Client lifecycle).

### Web: leader tab

*   Each tab asks for the Web Lock `<key>:leader`, where `<key>` is the storage key (Client lifecycle). The holder is the leader: it runs the `Connection`, `SyncEngine`, `Timelines` and the `Outbox` scheduler.
*   Other tabs (followers) read the same IndexedDB database. They write their own outbox entries in their own transaction, then post `outbox:kick` so the leader runs them now.
*   After every committed write, the writing tab posts the changed tables and room ids on the BroadcastChannel `<key>:bus`. Every tab's live queries re-read what changed. A missed message only delays a re-read until the next one, because the store is the source of truth.
*   Ephemeral events (typing, room presence, account presence) don't go through the store; the leader relays them over the BroadcastChannel.
*   **A follower has no socket.** Socket operations (typing, intent, delivered receipts, presence-id changes) go to the leader as `request` messages with a 5 s timeout; on timeout the call rejects with `leader_unavailable`. A follower makes its own read-only HTTP calls (`loadOlder` pages, attachment URLs) and writes the results in its own transaction.
*   The leader broadcasts its connection state whenever it changes and answers a `state?` request from a new tab, so every tab's `useConnection()` agrees.
*   A follower posts `room:view` for a mounted room only while its tab is visible: once at once when the tab becomes visible, then every 5 s. The leader joins the room channel for it and drops the view after 15 s without a `room:view`; then the 10 s linger of the Connection section applies.
*   **Visibility.** The leader should be visible when any tab is. A visible tab whose leader is hidden posts `takeover?`. A hidden leader answers by releasing the lock. If no answer comes in 5 s (a frozen tab), the visible tab requests the lock with `steal: true`.
*   When the leader closes, the lock passes to another tab, which starts the connection and finds every queued entry in the store (CUJ 7). An entry left in `sending` by a closed or crashed leader goes back to `queued`; resending is safe because of the `op_id`. A Playwright scenario kills the leader's page process mid-handoff, not only closes it.
*   `versionchange` from a newer SDK in another tab: this tab closes the database, releases the lock and shows a "reload" state through `useConnection()`.

#### Bus messages

Every bus message carries `v: 1` and `from` (the sending tab's id). A tab ignores a message with a higher `v` and shows `reload`.

| Message | Fields | Sent by | Meaning |
|---|---|---|---|
| `changed` | `tables`, `roomIds` | any tab, after a commit | live queries re-read these tables and rooms |
| `outbox:kick` | | follower | the leader runs the scheduler now |
| `room:view` | `roomId` | follower, every 5 s while a view is mounted and visible, and once when it becomes visible | the leader keeps the room channel joined |
| `ephemeral` | `kind` (`typing`, `presence` or `room_presence`), `payload` | leader | a live event relayed to every tab |
| `state` | `connection` | leader, on change | the connection state for `useConnection()` |
| `state?` | | a new tab | asks the leader for `state` |
| `request` | `id`, `kind`, `payload` | follower | typing, intent, delivered receipt or presence ids, for the leader to send over the socket |
| `response` | `id`, `ok`, `error?` | leader | answers a `request` |
| `takeover?` | | a visible follower whose leader is hidden | asks the hidden leader to release the lock |
| `logout` | | the tab that ran `logout()` | every tab closes the store |

### Codec boundary

```ts
interface Codec {
  encode(text: string, ctx: CodecContext): Promise<string>;
  decode(body: string, ctx: CodecContext): Promise<string>;
}
interface CodecContext { roomId: string; senderId: string; messageId?: string }
```

Both methods are async so that encryption fits; the identity codec, the default, resolves at once. Every body leaves through `encode` in the outbox and enters through `decode` in the live queries (the store keeps what the server sent). Live queries cache decoded text by message id and revision.

**Previews** are built in the core's inbox query, not in the kits.

*   The cached message is used only when its `sequence` is at least the room's `last_message_sequence`. Otherwise the preview is the room's `last_message_preview` through `decode`. This covers rooms with no cached message (most rooms after a cold start) and rooms whose cached messages are older than the newest one.
*   While the user's own send in the room is pending, that pending send is the preview.
*   With the identity codec the cached message and the server preview give the same text.
*   This is a deliberate change from the parent design's "never use server previews": after a cold start most rooms have no cached message, and without the server preview the inbox would show no text until each room is opened (see Alternative AB).
*   Encryption will need its own preview source, because a server preview of ciphertext can't be decoded; that is left to the encryption design.

### Presence and typing

*   **Presence.** The presence channel is joined with `activity` and `user_ids`, the union of all ids passed to mounted `usePresence` hooks. When the union exceeds `presence_query_max_user_ids`, the rest are fetched with `query` in batches. When the union changes, the SDK sends `query` for the new ids, debounced by 500 ms. `presence.updated` updates an in-memory map.
*   **Intent.** `setIntent(intent)` sends `intent:set` with the last seen version. On `version_conflict` the hook takes `details.intent` and `details.intent_version`, updates its state and rejects, so the app can decide again. This conflict belongs to presence, not to the outbox.
*   **Typing.** `typingUsers` comes from `typing` events on the room channel. An entry expires 6 s after its last `typing: true`, or at once on `typing: false` or a message from that user. `setTyping(true)` sends at most one frame per 3 s. `typing: false` is sent on `setTyping(false)`, on send and on unmount.
*   **In follower tabs** typing, intent, delivered receipts and presence-id changes are requests to the leader (see Web: leader tab).

### Showing attachments

`useAttachment(attachmentId)` returns `{ url, contentType, filename, status, refresh() }`. The core calls `GET /attachments/{attachment_id}/download` and keeps the URL in memory until 60 s before its `expires_at`, then fetches a new one when asked. `refresh()` fetches a new URL at once.

*   **Native:** `ui-native` shows images with `expo-image` and `cacheKey` set to the attachment id (a disk cache), so images already seen show offline. `logout()` clears the cache (`Image.clearDiskCache()`).
*   **Web:** `ui-web` loads images from the URL `useAttachment` returns and does not cache them, so they do not show offline (see Future Improvements). Video streams from the presigned URL.
*   **Expired URLs.** The media viewer calls `refresh()` when playback fails on an expired URL.
*   **URL fetches:** at most 4 in flight, and only for attachments on screen.

### Live queries and the inspector

*   **Snapshot model.** Each live query holds an immutable snapshot built from store reads. A hook subscribes with `useSyncExternalStore` and gets the same snapshot object until the query's content changes, so a re-render only happens on a real change.
*   **Invalidation.** Every committed write produces a change notice naming its tables and room ids (on the web, also the `changed` bus message). A query re-reads only when a notice names a table and a room it reads.
*   **Decode cache.** Decoded text is cached by message id and revision, so a re-read does not call `decode` again for an unchanged message.
*   **`inspect()`** returns a plain object for debugging: the connection state; each room's cursor against its high-water sequence number; outbox entries with their attempts and last error; and the `navigator.storage.persist()` result (web). It is exempt from Goal 3: its shape is not a stable API, and the demo apps' inspector panel is its only user.

### Public API and hooks

`createClient` returns a client with `start()`, `stop()`, `logout()`, `inspect()`, `resetLocalData()` and the actions below. Hooks read through `useSyncExternalStore`, so they run on React DOM, React Native and NitroUI's reconciler alike.

```ts
type LogLevel = "error" | "warn" | "info" | "debug";

interface ClientOptions {
  serverUrl: string;
  user: string;                  // the host's subject, the same value as the JWT `sub`
  getToken(opts: { forceRefresh: boolean }): Promise<string>;
  adapter: RuntimeAdapter;
  codec?: Codec;
  logLevel?: LogLevel;           // default "warn"
  logger?: (level: LogLevel, namespace: string, message: string, fields: unknown) => void;  // default: console
}

interface NaradaError {
  code: string;
  action: string;
  status?: number;
  details: unknown;
}

interface Message {
  key: string;                   // "c:" + client_message_id for a message with a client id (every message this client sends, pending or sent); else "id:" + id. Stable across the completion of a send and known before the first ticket reply.
  id: string | null;
  roomId: string;
  sender: { userId: string; displayName: string; avatarUrl: string | null };
  text: string | null;
  type: string;
  custom: unknown;
  replyToKey: string | null;
  createdAt: number;
  editedAt: number | null;
  deleted: boolean;
  canEdit: boolean; canDelete: boolean;   // own sent messages only, when edit_own / delete_own allow it now
  attachments: Attachment[];
  reactions: { emoji: string; count: number; mine: boolean }[];
  status: "pending" | "sent" | "failed";
  error?: NaradaError;
  uploadProgress?: number;
  retry(): void;
  discard(): void;
}
```

*   Actions in `useSend` and `useRoom` take message `key`s and return `Promise<void>`. The promise resolves once the write is stored, not once it is sent. It rejects with a `NaradaError` for `not_supported`, `limit_exceeded` (a new SDK error that names the limit and its value), `not_editable`, `storage_full` and `store_too_new`.
*   `remove(key)` on a failed send is `discard()` (see Outbox, "Writing an entry").
*   **SDK errors** (raised by the SDK, not listed in the server's catalog): `server_too_old`, `not_supported`, `limit_exceeded`, `not_editable`, `store_too_new`, `storage_full`, `attachment_missing`, `dependency_failed`, `leader_unavailable` and `user_mismatch` (the last is reported as the `signed_out` reason, see Client lifecycle). Codes missing from the catalog follow the fallback under HTTP, errors and logging.
*   `resetLocalData()` drops the cache group only. It keeps the outbox and hidden messages.

| Hook | Returns |
|---|---|
| `useConnection()` | `{ state: "starting" \| "connecting" \| "online" \| "offline" \| "stopped" \| "signed_out" \| "blocked" \| "reload", reason?, error? }`; `reason` is one of `unauthorized`, `device_revoked`, `user_mismatch`, `logged_out`, `account_suspended`, `server_too_old`, `versionchange` |
| `useInbox({ archived? })` | `{ rooms, isLoading }`; rooms are sorted by activity, each with decoded preview, unread count, muted, archived |
| `useRoom(roomId)` | room, members, my membership and permissions; `markRead()`, `setMuted()`, `setArchived()`, `hide()` |
| `useMessages(roomId)` | `{ messages, loadOlder(), hasOlder, isLoadingOlder }`; each message is a `Message` (above) |
| `useSend(roomId)` | `{ send(text, { attachments?, replyTo?, custom? }), edit(key, text), remove(key), react(key, emoji, on), hideMessage(key) }` |
| `useTyping(roomId)` | `{ typingUsers, setTyping(isTyping) }` (throttled to one `typing` frame per 3 s) |
| `usePresence(userIds)` | `{ statuses, setIntent }`; `statuses` has one status per user |
| `useClient()` | **added:** the client, for actions not covered above (inspector, logout) |
| `useMessage(roomId, key)` | **added:** one message, for reply previews and the media viewer, without subscribing to the whole room |
| `useAttachment(attachmentId)` | **added:** `{ url, contentType, filename, status, refresh() }` for one attachment (Showing attachments) |

The three additions avoid kits reaching into core internals: `useClient` gives screens the inspector and logout, `useMessage` keeps a reply preview from re-rendering on every new message, and `useAttachment` gives a kit a download URL without calling the server itself.

### UI kits

Both kits have the same component list, props and theme token names; only the rendering differs.

**Screens and list:**

| Component | Native (`@narada/ui-native`) | Web (`@narada/ui-web`) |
|---|---|---|
| `InboxScreen`, `RoomRow` | FlashList v2 | `@tanstack/react-virtual` |
| `RoomScreen` | header, list, typing, composer, connection banner | same |
| `MessageList` | FlashList v2 `startRenderingFromBottom` + `onStartReached`, not inverted (ported from private app C) | virtual list anchored to the bottom, keeps position when older pages load |

**Parts:**

| Component | Native (`@narada/ui-native`) | Web (`@narada/ui-web`) |
|---|---|---|
| `MessageBubble` | grouping and corner radii (rules below), shared in `@narada/react` and ported from private app A's thread builder | same logic, shared in `@narada/react` |
| `Composer` | `react-native-keyboard-controller`, line growth, drafts per room (in memory: kept across navigation, not across restarts) | textarea, Enter to send, drafts per room (in memory) |
| `TypingIndicator`, `ReactionBar`, `AttachmentGrid`, `ConnectionBanner` | React Native views styled from the tokens | DOM elements styled from the tokens |
| `MediaViewer` | full-screen React Native view, ported from private app B; images through `expo-image` | dialog that Escape closes; images from the URL `useAttachment` returns (see Showing attachments) |

The inspector is an API (`client.inspect()`); its panel lives in the demo apps, not in the kits.

*   **Theme:** one token object passed to `NaradaThemeProvider`. Tokens reach components only through the provider.
*   **Slots:** every screen-level component takes `components={{ MessageBubble, RoomRow, Composer, ... }}`; a slot gets the same props as the built-in part (CUJ 10).
*   **Shared logic** that is not rendering (message grouping, day separators, reply snippets, the in-memory draft store) lives in `@narada/react`, so both kits and NitroUI apps use one copy.
*   **Attachments:** the kits don't pick files. The app passes `pickAttachments()`, which returns file references (`expo-image-picker` in the demo), so the kit adds no media dependency.
*   **Peer dependencies of `ui-native`:** `react-native`, `@shopify/flash-list` 2.x, `react-native-keyboard-controller`, `react-native-reanimated`, `expo-image`.

**Tokens** (one set for both kits):

| Group | Tokens |
|---|---|
| Colors, each with a light and a dark value | `background`, `surface`, `text`, `textMuted`, `border`, `accent`, `onAccent`, `bubbleMine`, `onBubbleMine`, `bubbleTheirs`, `onBubbleTheirs`, `danger` |
| Radii | `bubble`, `bubbleJoined`, `input`, `avatar` |
| Spacing | `xs`, `s`, `m`, `l`, `xl` |
| Type | `fontFamily`; `body`, `caption` and `title`, each with a font size, a line height and a weight |

The default values (pixel sizes, font sizes and line heights) are defaults in `theme/*` in each kit, not part of this design.

**Props:**

| Component | Props |
|---|---|
| `InboxScreen` | `onOpenRoom`, `components` (slots) |
| `RoomScreen` | `roomId`, `components` (slots), `pickAttachments` |
| `MessageList` | `roomId`, `components` (slots), `onRetry`, `onLongPress` |
| `MessageBubble` | `message`, `position: "single" \| "first" \| "middle" \| "last"`, `isMine`, `showSender`, `onRetry`, `onLongPress` |
| `RoomRow` | `room`, `onPress` |
| `Composer` | `roomId`, `replyTo`, `onCancelReply`, `pickAttachments` |
| `TypingIndicator` | `users` |
| `ReactionBar` | `message`, `onReact` |
| `AttachmentGrid` | `attachments`, `onOpen` |
| `MediaViewer` | `attachmentIds`, `index`, `onClose` |
| `ConnectionBanner` | `state` |

**Layout rules** (shared logic in `@narada/react`):

*   Messages group when they have the same sender, fall on the same local day, the later one is at most 5 minutes after the earlier, and neither is a system message.
*   A bubble uses the `bubble` radius everywhere except on the sender's side where it joins its neighbor, where it uses `bubbleJoined`.
*   A day separator goes before the first message of each local calendar day.
*   In the web kit, Escape closes the media viewer and cancels a reply.

**Motion** uses one "crisp" tone:

*   enter is longer than exit; the durations and the curve are defaults in `theme/*`;
*   tap feedback is not animated;
*   a new message slides up a short distance while fading in;
*   no idle or looping animation, and no motion unless something happened;
*   with reduced motion, slides become fades.

### Demo host, demo apps and the NitroUI example

*   **`apps/demo-host`:** a small Node server (Hono). It signs a demo user in by name (no password), signs the Narada JWT itself, and creates direct chats and groups through the admin API. It signs its own JWT, rather than calling the server's dev-only token mint route, because it is the reference integration that real hosts copy ([`host-integration.md`](../host-integration.md)). It reads `NARADA_HS256_SECRET` (the name the server uses) and `NARADA_ADMIN_KEY` from environment variables; CI sets `NARADA_ADMIN_KEY` from `SMOKE_ADMIN_KEY` in `server/compose.smoke.yaml` (see Testing, "CI"). Seeding uses the one shared script in `tools/server/seed.ts`.
*   **Demo host safety.** The host is for development only. It listens on 127.0.0.1 by default; listening on another address needs `DEMO_HOST_INSECURE=1`. It refuses to start with `NODE_ENV=production`. A header comment in its sign-in file marks the part a real host must replace with real authentication.
*   **`apps/demo-web`:** Vite + React, `@narada/web` and `@narada/ui-web`.
*   **`apps/demo-native`:** Expo Router dev build for iOS and Android, `@narada/react-native` and `@narada/ui-native`. A `scenarios` build variant adds the scenario runner screen, so there is one native app to build and maintain.
*   **`examples/minimal-web`:** the 30-line integration of Goal 8.
*   **`examples/nitro`:** an inbox and one room built on the hooks with NitroUI's own components.

### Testing the correctness checks

The nine checks of Goal 1 are written once, in `packages/scenarios`, against the public API. Each scenario drives two clients (the client under test, and the peer client as a second member) and controls a **test proxy** between the client under test and the server.

#### Proxy and setups

```text
  scenario runner ──control (HTTP)──► test-proxy ◄──► Narada server (pinned server commit)
        │                              ▲
        └── drives the client under ───┘  (web page, React Native app, NitroUI app)
            test in a host
            the peer client runs in Node next to the runner
```

`test-proxy` forwards HTTP and WebSocket traffic and takes these rules (the `type` strings are those of `Rule` in `packages/adapter-tests/src/proxy.ts`, Group 5):

| Rule | Effect | Used by |
|---|---|---|
| `drop_response` | drops the response of the next request matching a path, after the server has handled it | "Lost response" |
| `hold_events` | holds back `room.event` frames for one room; removing the rule releases it and drops the held frames | "Sequence gap", "Large gap" |
| `cut` | cuts every connection; takes an optional close code, and with none sends no close frame | "Offline send" and every reconnect |
| `delay` | delays a route | "Dependent writes" |
| `respond` | answers the next request matching a method and path with a given status and body, without forwarding it | "Forced resync", "Hidden elsewhere" |
| `fail_ticket` | makes the next ticket call fail with a chosen error | `device_revoked` and `account_suspended` cases |
| `refuse_upgrade` | refuses WebSocket upgrades | "WebSocket refused" |
| `inject_binary` | sends one binary frame to each open client socket | the socket suite's binary-frame check |

**Setups that need a rule:**

*   "Large gap": the proxy holds the room's events while the runner posts more than 1,000 messages as `bob` through the admin `POST /admin/v1/rooms/{room_id}/messages` with `sender_subject` (the admin API is not rate limited; at the default `send` limit of 40/min the client API would take 25 minutes), then `bob`'s client edits and deletes an older one; the proxy then lets the client under test reconnect. Expected: the room's older cached messages are dropped, the newest page shows, scrolling up loads older pages, and the edited and deleted messages show their current state.
*   "Forced resync" and "Hidden elsewhere" use `respond` to return `409 sync_cursor_expired`.
*   "Dependent writes" delays the send's POST by 2 s so the send is `sending`; the edit and the reaction are made during that time. Expected: the message ends with the edited text and `edited_at` set, and the reaction present, both applied after the send. The fold-into-queued case (an edit of a queued send) is a unit test (see Detailed Implementation Plan).

**Scenarios beyond the nine checks**, listed apart from them:

*   a follower tab edits while the leader sends;
*   a 1,000-room cold start against the server's default rate limits;
*   first render before the first response;
*   WebSocket refused: the proxy refuses upgrades, and sends still go out;
*   hidden leader: a visible follower takes over from a hidden leader, including a frozen one.

#### Hosts

The same scenarios run in Node (with the web adapter on `fake-indexeddb` and the `ws` package, for fast unit CI), in Playwright pages (web adapter, real IndexedDB, two tabs for "Leader handoff" and the hidden-leader scenario), in the `scenarios` variant of `apps/demo-native` on an iOS simulator and an Android emulator, and in a NitroUI harness test (1c).

The runner listens on port 7357: HTTP for the token route (`GET /token?subject=`), WebSocket for hosts. A host connects to `ws://<runner>:7357/host`. The runner sends `{step, scenario, action, args}`; the host answers `{step, ok, value?, error?}`. Each host has a restart primitive, which the scenarios use for "survives an app restart":

| Host | How it reaches the runner | Restart |
|---|---|---|
| Node | next to the runner | dispose the client and create a new one on the same store |
| Browser page | the address is in the page URL | `page.reload()` |
| Android emulator (`scenarios` variant) | `adb reverse` of the runner, proxy and S3 ports | kill and relaunch the app (Maestro `stopApp` and `launchApp`) for "Offline send" and "Upgrade"; `DevSettings.reload()` for fast loops |
| iOS simulator (`scenarios` variant) | localhost | the same |
| NitroUI harness | localhost on iOS, `adb reverse` on Android | dispose and recreate the client in the same JS context (weaker than a reload) |

The NitroUI harness is `nitro-ui test --platform ios` or `--platform android`, which runs `*.harness.ts` files on a simulator or emulator.

On native, the server's public address must also pass through the proxy: the Compose override sets `NARADA_PUBLIC_URL` to the proxy's address, so the ticket's `socket_url` goes through it, and sets the S3 public endpoint to an address devices can reach. A scenario self-check fails if the socket did not pass through the proxy.

#### Upgrade

"Upgrade" has a test-only store version 2 in 1a. Its steps add a payload field to outbox rows and migrate rows written by 1a's real writer at version 1 and loaded through the adapter at the old `StoreSchema`. Fixtures are JSON row dumps per table, loaded through the adapter, not engine files. From 0.2.0 on, the previous release's fixture is committed and the real upgrade is tested. A second test opens a newer store with older code: with an empty outbox the database is recreated, otherwise `store_too_new`.

#### Conformance

`@narada/adapter-tests` exports `storeSuite(h, open, opts)` and `socketSuite(h, ctx)`; `h` is a `SuiteHost` with a Vitest binding and a plain binding for device hosts (signatures in Groups 3 and 5 of the plan).

*   The socket suite runs against the pinned server commit and the proxy: a real ticket accepted through the subprotocol, close codes 1000/1006/1009, send order.
*   The store suite checks atomic commit and rollback, key ordering of mixed keys, ranges on indexes, `count`, reopen, that a reader never sees uncommitted rows, and `store_too_new` for a stored schema version higher than the code's.
*   The test "awaiting a non-transaction promise fails" is in the suite for IndexedDB engines only (see Store, "Fetch first, then write").

#### CI

*   **Pull requests:** unit tests, Node scenarios, Playwright on Chromium, Firefox and WebKit, and the React Native scenarios on the Android emulator (Linux KVM runner).
*   **Nightly and before every release:** the React Native scenarios on the iOS simulator, the NitroUI harness, and the whole suite against the minimum server commit. These are separate because macOS runners cost more.
*   **Server for CI:** the server repository's own Compose files at the pinned server commit, with a small override that sets ports, the proxy address, the S3 public endpoint and the allowed browser origins. Scenarios run with the server's default rate limits. Pull requests use the pinned server commit; the nightly job and release runs also use the minimum server commit. The two configuration sources are:
    *   `server/compose.yaml`: Postgres, S3-compatible storage and the HS256 secret (`NARADA_HS256_SECRET`);
    *   `server/compose.smoke.yaml`: the admin key (`SMOKE_ADMIN_KEY`, which CI passes on as `NARADA_ADMIN_KEY`).
*   **iOS server setup.** GitHub's macOS runners have no Docker, so iOS jobs run the server natively: Postgres and SeaweedFS from Homebrew, Erlang and Elixir from the server's `.tool-versions` through `mise`, and a `mix release` cached by server commit. `tools/server/macos-native.sh` starts them with the same environment as the Compose files (read from them with `yq`) plus the override's values.
*   **Weekly:** the protocol drift job against the server's `main` (see `@narada/protocol`).

### What is reused

The maintainer's earlier private apps talk to a protocol close to Narada's (per-room sequence numbers, `client_message_id`, history and event replay). Their code is surveyed privately; the parts worth keeping are listed here by role. Each is rewritten into the new repository with product names and domain-specific columns removed; nothing is copied with its history. The private sources are provenance only: no package depends on them.

| Source (private) | Becomes | How |
|---|---|---|
| Private app A: socket layer with an injectable socket, per-room gap check, typing throttle | `Connection`, gap check, typing throttle | port; its phoenix.js reconnect is replaced by the core's |
| Private app B: event-sourced SQLite repository, outbox processor, migration runner | timeline apply rules, outbox runner, migration runner | logic moved onto the `Store` interface; its flat queue becomes the entry graph |
| Private app B: socket wrapper with a connection-generation guard and connect timeout | `Connection` | port |
| Private app C: FlashList v2 chat list (no inversion), composer, merge by `client_message_id` | `ui-native` list, composer, pending-send merge | port nearly as-is |
| Private app A thread builder and private app B grouping tests | shared grouping in `@narada/react` | port with tests |
| The NitroUI support-chat app: WebSocket shim, grouping, bottom anchoring | `@narada/nitro` socket (rewritten to the rules under Runtime adapter interface), `examples/nitro` | rewrite the shim; port grouping and anchoring |
| NitroUI's `nitro-mmkv` module layout | NitroUI SQLite module | template only |

Facts from the surveys that the design depends on: phoenix.js 1.8 calls `authToken()` synchronously; the NitroUI support-chat app's shim reports close code 1000 for drops, so phoenix.js would not reconnect; NitroUI's `send` returns a promise and can reorder on iOS; NitroUI has no SQLite module, no `crypto.randomUUID` and no global `WebSocket`; its list has no scroll-to-index and doesn't keep its position when rows are added above.

### NitroUI (release 1c)

*   **SQLite module** (`packages/nitro/native/`): `nitro.json` (bare), `packages/nitro/native/src/specs/HybridDatabase.nitro.ts` (the interface is in Group 19 of the plan), shared C++ over the SQLite amalgamation, `Package.swift` for iOS, CMake for Android. It must pass the same `storeSuite`. Proving it builds and passes is 1c's first task. The adapter's other parts (socket, app state, upload, background close, hashing) follow Runtime adapter interface.
*   **History paging ("Load earlier"):** NitroUI's list can't keep its position when rows are added above. The example loads older pages only on an explicit "Load earlier" row until NitroUI adds that.

### Changes from the parent design

*   **Required `user` option.** `createClient` takes `user` so the store opens before any request (Client lifecycle).
*   **One database for cache and outbox** instead of two (Alternative Q).
*   **One cached range per room instead of holes.** The parent allowed several ranges per room, which could show stale content after a large gap (Timelines; Alternative AC).
*   **Previews may use the server preview** when no fresh cached message exists (Codec boundary; Alternative AB).
*   **`done` instead of `sent`** for a finished outbox entry (Outbox, "Entry model").
*   **Replay-error handling.** `cursor_below_floor` and `cursor_after_high_water` reopen the room instead of replaying from the floor (Timelines).
*   **`useInbox({ archived })`** takes an option and returns `{ rooms, isLoading }`, and three hooks are added: `useClient`, `useMessage` and `useAttachment` (Public API and hooks).
*   **Two-phase start.** `start()` resolves after the local phase, and an older server shows as `blocked` with `server_too_old` instead of failing at start (Client lifecycle).
*   **Replay up to 1,000 events** instead of one page (Timelines).
*   **Previews built in the core's inbox query** instead of the kits (Codec boundary).

## Alternatives Considered

The parent design's alternatives A to O (react-native-web, a NitroUI kit, a custom socket client, MMKV, a flat outbox, writes over the socket, SQLite on OPFS, a SharedWorker and others) still stand. These are the choices made in this document.

### Alternative P: Pending sends as message rows with a temporary sequence number

*   **Pros**: The room view reads one table. Sorting and grouping need no merge step.
*   **Cons**: A pending message needs a fake sequence number that sorts after the newest real one, and must be re-keyed when the server assigns the real one. Two live events or a replay arriving during that re-key can show the message twice. The fake number also leaks into the cached range, which must then skip it.
*   **Reason for Rejection**: Keeping pending sends only in the outbox, keyed by `client_message_id`, makes the completion of a send one transaction (write the message, mark the entry `done`), and the timeline holds only real sequence numbers.

### Alternative Q: Separate databases for the cache and the outbox

*   **Pros**: Dropping the cache is deleting a database. A cache bug cannot corrupt the outbox file.
*   **Cons**: IndexedDB transactions cannot span two databases, and SQLite needs `ATTACH` with its own locking rules. "Write the message and update the outbox entry" would become two commits, and a crash between them shows the message twice or loses the pending state.
*   **Reason for Rejection**: One transaction per change is a requirement of the parent design. Two table groups in one database keep it; the cache is dropped by clearing its tables.

### Alternative R: A SQL store interface on every runtime

*   **Pros**: One schema and one query language. Native adapters would be thin.
*   **Cons**: On the web it needs SQLite in WebAssembly, which the parent design rejected (the parent's Alternative N). Writing SQL against IndexedDB means a query translator.
*   **Reason for Rejection**: The record store (get, ranges on indexes, put, delete, inside a transaction) maps directly onto both IndexedDB and SQLite and is what the core needs.

### Alternative S: An existing local-first library (RxDB, WatermelonDB, TanStack DB, Replicache)

*   **Pros**: Reactive queries, storage engines and multi-tab handling already written and tested.
*   **Cons**: Each brings its own sync model (document replication, pull/push endpoints or a mutation log) that doesn't match Narada's per-room sequence numbers and catalog-driven retries, so the core would have to work around it. WatermelonDB is React Native only. RxDB's SQLite storage, which React Native would need, is a paid plugin. None runs on NitroUI's module environment without work.
*   **Reason for Rejection**: The protocol-specific parts (timelines, outbox, sync) are the bulk of the work either way. A small store interface keeps the core dependency-free except for phoenix.js.

### Alternative T: An in-memory state store (Zustand or Redux) persisted in the background

*   **Pros**: Familiar to React developers, fast reads, simple subscriptions.
*   **Cons**: A write exists only in memory until the next persist, so a crash after "send" loses the message. Two tabs would each hold their own state.
*   **Reason for Rejection**: Goal 1's offline send and leader handoff need every user action committed before it is shown. The store is the source of truth; live queries keep a memory snapshot only for rendering.

### Alternative U: Hooks built on TanStack Query

*   **Pros**: Request caching, retries and loading states are built in; many React developers know it.
*   **Cons**: Its cache is keyed by request, not by room and sequence number, so live events would have to patch query results by hand. Offline mutations with dependencies are out of its scope. It is one more dependency the NitroUI bundle must resolve.
*   **Reason for Rejection**: The core already owns caching, retries and state; the hooks only need `useSyncExternalStore` over its snapshots.

### Alternative V: Ship all of stage 1 as one release

*   **Pros**: One announcement; every runtime has the same features from day one.
*   **Cons**: The NitroUI SQLite module and the upstream socket patches are unproven. Any delay there holds the web and React Native releases.
*   **Reason for Rejection**: Releases 1a, 1b and 1c ship in order, each usable on its own (Goal 10).

### Alternative W: Correctness tests written per runtime (Detox, React Native Testing Library, Playwright)

*   **Pros**: Each test uses the runtime's native tooling.
*   **Cons**: Nine checks written three or four times drift apart, and a fix on one runtime is not proved on the others.
*   **Reason for Rejection**: Scenarios written once against the public API, run in each host with one fault-injecting proxy, prove the same behavior everywhere.

### Alternative X: Correctness tests against a mock server

*   **Pros**: Fast and needs no Postgres.
*   **Cons**: The mock would encode our reading of the protocol, so a misunderstanding passes on both sides. It drifts from the server.
*   **Reason for Rejection**: The scenarios run against the pinned server commit through the proxy. Unit tests of single modules can still use fakes.

### Alternative Y: An inverted list for the message timeline

*   **Pros**: The common React Native pattern for chat; new messages at the bottom without measuring.
*   **Cons**: Inverted lists reverse reading order for screen readers, flip scroll indicators and gestures, and make "scroll to a message" error-prone.
*   **Reason for Rejection**: FlashList v2 renders from the bottom without inversion (`startRenderingFromBottom`, `onStartReached`), which private app C already ships.

### Alternative Z: Join every room's channel

*   **Pros**: Live events for every room without the inbox topic.
*   **Cons**: `socket_max_channels` caps joins, and an account with hundreds of rooms would exceed it and multiply server load.
*   **Reason for Rejection**: The protocol's design is the inbox topic for every room plus room channels for open rooms; the SDK follows it.

### Alternative AA: phoenix.js's built-in reconnect

*   **Pros**: No code; phoenix.js already reconnects and rejoins.
*   **Cons**: It skips reconnecting after a clean 1000 close, which the NitroUI support-chat app's shim reports for drops. It reconnects with whatever `authToken()` returns synchronously, so it can't fetch a fresh ticket first, and it can't stop on `device_revoked` or `account_suspended`, which only the ticket call reveals. (Jitter alone would be possible through a custom `reconnectAfterMs`.)
*   **Reason for Rejection**: The core owns the reconnect timer and asks for a new ticket on every attempt, so the ticket's error decides whether to stop.

### Alternative AB: Previews only from cached decoded messages

*   **Pros**: Follows the parent design as written ("never use server previews"). A preview is always text the codec decoded, so encryption needs no special case.
*   **Cons**: After a cold start most rooms have no cached message, so the inbox would show no text until each room is opened. A cached message can also be older than the room's newest one.
*   **Reason for Rejection**: The inbox must be useful after one round trip. The core uses the cached message only when it is the newest, and otherwise the server preview through `decode`.

### Alternative AC: Several cached ranges per room, with holes (the parent design)

*   **Pros**: After a large gap, older cached messages stay available offline, and no reload is needed.
*   **Cons**: It needs a `ranges` table and merge and join logic. Events in the gap are not replayed, so a message edited or deleted in the gap shows old content when the user scrolls into the hole.
*   **Reason for Rejection**: One cached range per room has no holes and no stale content. Above 1,000 events a reload costs less than replay, and older history loads from the server as the user scrolls.

## Risks & Mitigations

| Risk | Category | Impact | Mitigation |
|---|---|---|---|
| IndexedDB transactions auto-commit when the callback awaits something else | Correctness | A message and its outbox change commit apart | Fetch first, then write (see Store); the store suite awaits a timer inside `write` and expects an error, not a partial commit (IndexedDB engines only) |
| A follower tab and the leader change one outbox entry at once | Correctness | A send rewritten after it was sent | Every rule runs inside one readwrite transaction on `outbox`; a Playwright scenario edits in the follower while the leader is sending |
| The leader tab is hidden or frozen while another tab is visible | Correctness | The visible tab has no live connection | The `takeover?` bus message, then `steal: true` after 5 s without an answer; followers post `room:view` only while visible; a Playwright scenario with a hidden leader |
| Full resync drops every cached message | Experience | After a long time away, rooms reload from the network | Kept on purpose: hides and deletes made while away must not show, and stale rows cannot be told apart. The inbox still renders from the snapshot's first page, and the outbox is untouched |
| A gap above 1,000 events drops the room's older cached messages | Experience | After a large gap, older messages are not available offline until the user scrolls and loads them | Accepted: up to 1,000 events (10 `/events` pages) are replayed, which keeps the cache after a short absence; above that, a reload costs less than replay |
| A send with attachments reorders | Experience | A message whose upload is slow appears after later messages, and the sender sees it move | Deliberate: a slow upload must not hold later sends. Send order is otherwise kept at the final `POST /messages` |
| Delivered receipts are sent only for joined rooms | Experience | "Delivered" means "received while the room was open on some tab or screen" | Accepted for stage 1; stage 2a revisits it with push checkpoints |
| Older code meets a newer store (an app rollback) | Rollout | The cache is lost, or the start fails with `store_too_new` | With an empty outbox the database is recreated and only the cache is lost; otherwise `store_too_new`, so queued writes are never dropped silently. Outbox payload changes are additive where possible |
| Safari deletes a site's IndexedDB after 7 days without use | Durability | Offline messages on the web are not durable across a week away | `navigator.storage.persist()` is requested and reported in `inspect()`; documented for apps |
| FlashList v2 or keyboard-controller change behavior in a minor release | Dependency | Native kit breaks on an app's upgrade | Peer ranges pinned to tested minors; `demo-native` runs the scenarios on each Renovate bump |
| Native scenario CI is slow or flaky on emulators | Schedule | Releases wait on reruns | Android per pull request, iOS nightly; scenarios use the proxy, not timing, to create faults; a flaky scenario is quarantined with an issue, never retried silently |
| The native macOS server setup drifts from the Compose stack | Correctness | iOS runs pass or fail for setup reasons | The script reads its environment from the Compose files; the Android job on Compose runs the same scenarios on every pull request |
| NitroUI SQLite module or socket patch blocked | Dependency | 1c waits | 1c is last and gates nothing (Goal 10) |
| Rate limits (feature level 5) throttle recovery on a large account | Correctness | Cold start returns `rate_limited` | The outbox and sync honor `retry_after`; one Node scenario runs a 1,000-room cold start against default limits |
| Ported code carries private product or domain names | License / privacy | Private details leak into an Apache-2.0 repository | Files are rewritten, not copied. CI runs the hygiene checks (see Repository and tooling), including a denylist whose term list is a CI secret |
| The `narada` npm organization is not registered or is taken | Release | The first publish fails or needs another scope | Register the organization before the first publish; one fixed version group makes a rename a single workspace change |
| Pinned server commits fall behind the server, or the server has no tags | Dependency | The SDK targets a contract that has moved | The weekly drift job opens an issue; the minimum server commit runs nightly; pins move to tags once the server has releases |
| Message text is stored in plaintext in the web cache | Security | Someone with access to the browser profile can read cached messages | Deleted on logout; documented. At-rest encryption on the web is a future improvement |
| The demo host signs anyone in without a password | Security | Anyone who reaches the host can act as a demo user | It listens on 127.0.0.1 by default, other addresses need `DEMO_HOST_INSECURE=1`, and it refuses production mode |
| The device stays registered when the revoke fails at logout | Security | A stolen copy of the store has a live device | `logout()` resolves `{ revoked: false }` so the app can retry |
| The app passes the wrong `user` | Security | One user's session runs on another user's store | Every token's `sub` claim is checked against `options.user`; a mismatch stops the client with `user_mismatch` and deletes nothing |

--------------------------------------------------------------------------------

## Non-Functional Requirements

*   **Security & Privacy**
    *   The SDK never stores the user's JWT or a socket ticket; both stay in memory. `getToken` is the app's.
    *   Logs pass through one redactor (see HTTP, errors and logging). `logLevel` defaults to `warn`; debug logging is off unless the app turns it on.
    *   Message text is stored unencrypted at rest by default, in the app's sandbox (native) or the origin's IndexedDB (web). `@narada/react-native` accepts a SQLCipher key for apps that need encryption at rest. The web has no at-rest encryption in stage 1.
    *   `logout()` revokes the device before deleting local data (see Client lifecycle), so a stolen copy of the store has no live device.
    *   The demo host is development only (see Demo host, demo apps and the NitroUI example).
*   **Performance & Latency**
    *   A room the device has seen renders cached messages before any request returns (Goal 6), measured in the scenarios as "first render before first response".
    *   Opening a cached room reads one page (50 messages) from the store; scrolling reads further pages, never the whole room.
    *   Live queries re-read only the tables and rooms named in a change notice.
    *   Bundle budget, minified and gzipped, checked in CI with `size-limit`: `@narada/core` 45 kB plus phoenix.js (raised from 30 kB during the build: the outbox, uploads and the multi-tab roles alone took core to about 30 kB); `@narada/web` 15 kB plus Dexie; `@narada/react` 5 kB.
    *   At most 4 outbox requests in flight; delivered receipts at most once per room per second.
*   **Rollout & Rollback**
    *   Every release is a `0.x` npm version. An app rolls back by installing the previous version.
    *   Older code that meets a newer store follows the rollback rule under Upgrades: an empty outbox means the database is recreated and only the cache is lost; otherwise the start fails with `store_too_new` and the app is told to clear data or upgrade. The trade-off is in Risks.
    *   Two server commits are tested: the minimum server commit (the commit that set feature level 4) and the pinned server commit. The CI tiers are under Testing.

--------------------------------------------------------------------------------

## Additional Resources

*   Server repository: [`client-platform.md`](client-platform.md) (parent design), [`client-api-v1.md`](client-api-v1.md), [`realtime.md`](../protocol/realtime.md), [`errors.md`](../protocol/errors.md), [`host-integration.md`](../host-integration.md), [`openapi.yaml`](../openapi.yaml).
*   Private surveys of the maintainer's earlier chat apps and of NitroUI; the facts this design uses from them are listed under "What is reused".
*   NitroUI pull requests [#1253](https://github.com/margelo/nitro-ui/pull/1253) (subprotocols) and [#996](https://github.com/margelo/nitro-ui/pull/996) (close codes).

## Future Improvements

*   **Encryption at rest on the web**, for example a key held outside IndexedDB.
*   **Full-text search in the local cache:** search is server-side until stage 3; a local index could serve offline search later.
*   **A SharedWorker on desktop browsers** to save one socket per extra window, if the leader tab proves costly.
*   **NitroUI list paging without "Load earlier"** once NitroUI's list can keep its position when rows are added above.
*   **Offline images on the web:** a cache keyed by the storage key and included in the logout wipe.

--------------------------------------------------------------------------------

## Detailed Implementation Plan

Group 0 is a pull request to the server repository and merges first; its paths are server-repository paths. All other paths are relative to the new `narada-client` repository, except paths starting with `server/`, which point into the server repository. Every other group is one pull request, except Groups 8 and 9, which split into two. Each pull request leaves CI green. Groups 1–14 are release 1a (npm 0.1.0), Groups 15–18 release 1b (0.2.0), Groups 19–21 release 1c (0.3.0).

**Fixed choices** (exact versions are in `package.json` and the lockfile): ESM only; TypeScript strict with `isolatedDeclarations`, so tsdown emits declarations without the compiler API; React 19 as a peer dependency; phoenix.js 1.8; Dexie 4; expo-sqlite on Expo SDK 58; FlashList 2; Node 24 with pnpm; `jose` for the demo host; `@testing-library/react` with jsdom; `@testing-library/react-native`.

**Conventions for every group**

*   Each package's group also creates its `package.json`, `tsconfig.json` (extends `tsconfig.base.json`), `tsdown.config.ts`, `vitest.config.ts` and `src/index.ts`. Platform and kit packages list `@narada/core` as a dependency and React / React Native / Expo modules as peer dependencies.
*   `packages/core/src/index.ts` exports only the names in Public API and hooks (`createClient`, `NaradaError`, the public types, `Codec`), and `packages/react/src/index.ts` only `NaradaProvider` and the hooks. An `index.test.ts` in each snapshots the export list, so a new export is a reviewed change (Goal 3).
*   Private (never published): `@narada/scenarios`, `@narada/test-proxy`, everything under `apps/` and `examples/`. The Changesets config sets `privatePackages: { version: false, tag: false }`.
*   Every subsystem added after Group 4 is a `Service` (see Group 4) and its group modifies `packages/core/src/client.ts` to register it.

### Group 0: Server documentation fix (server repository)

| File | Action | What and why |
|---|---|---|
| `docs/client-quickstart.md` | Modify | The example (line 154) passes `authToken: async () => …`. phoenix.js 1.8 calls `authToken()` synchronously on every connect (`phoenix.mjs`: `closure(opts.authToken)`, then `btoa(this.authToken())`), so it sends `[object Promise]` and every connect is refused. Replace lines 150–155 with the snippet below; later lines change `ticket.user_id` to `current.user_id`; the surrounding prose stays |
| `docs/protocol/realtime.md` | Modify | The same fault in the example (line 65). Replace the code block at lines 61–68 with the same snippet. In the prose at lines 56–57, after "it runs on every connect", add "; it must return the ticket string, not a Promise" |
| `docs/designs/client-platform.md` | Modify | Link to this design from "Client, stage 1 onward" |

`docs/client-quickstart.md` (replaces lines 150–155 of that file, `const ticket = …` through `socket.connect();`):

```js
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

`docs/protocol/realtime.md` (replaces the code block at lines 61–68): the same snippet.

### Group 1: Repository scaffold

| File | Action | What and why |
|---|---|---|
| `package.json`, `pnpm-workspace.yaml`, `.npmrc`, `.nvmrc` | Create | Workspace root, Node and pnpm versions pinned so CI and laptops match |
| `tsconfig.base.json` | Create | Strict settings and `isolatedDeclarations`, which every package extends |
| `eslint.config.js` | Create | Includes the `no-restricted-imports` rules of Goal 5: `@narada/core` and `@narada/react` cannot import platform packages; kits and apps import package entry points only |
| `renovate.json` | Create | Renovate configuration for dependency update pull requests |
| `.github/workflows/ci.yml` | Create | lint, typecheck, unit tests, build, `size-limit`; later groups add jobs (the app-line count step comes in Group 14) |
| `.size-limit.json` | Create | Three entries matching the Performance NFR (minified and gzipped): `@narada/core` 45 kB, ignoring `phoenix`; `@narada/web` 15 kB, ignoring `dexie` and `@narada/core`; `@narada/react` 5 kB, ignoring `react` and `@narada/core`. Group 1 creates the file empty; Group 4 adds the core entry, Group 10 the web entry, Group 11 the react entry |
| `scripts/count-app-lines.ts` | Create | Counts non-blank, non-comment lines of `examples/minimal-web/src/**` per Goal 8; CI fails above 30. Its CI step is added in Group 14 (with `examples/minimal-web`) |
| `.github/workflows/release.yml` | Create | Changesets version pull request and publish with npm provenance, on `main` only. Permissions `contents: write`, `pull-requests: write`, `id-token: write`; npm token secret `NPM_TOKEN`; runs `denylist-check` before publish |
| `.changeset/config.json` | Create | One fixed version group for all `@narada/*` packages; `privatePackages: { version: false, tag: false }` |
| `LICENSE`, `NOTICE`, `README.md`, `CONTRIBUTING.md`, `SECURITY.md`, `CODE_OF_CONDUCT.md` | Create | Apache-2.0 and project basics; README states the supported server feature levels. `SECURITY.md` points to GitHub private vulnerability reporting, and contact addresses use `noreply` or `example.com`, so `check-hygiene` passes |
| `scripts/check-hygiene`, `.hygiene-allow`, `.gitleaks.toml` | Create | The server repository's `scripts/check-hygiene`, copied; a new `.hygiene-allow` and `.gitleaks.toml` for this repository (allow `tools/server/` and test fixtures only; the server's `server/…` entries are not copied) |
| `scripts/denylist-check` | Create | `DENYLIST` holds one term per line, matched case-insensitively as fixed strings (`grep -iF -f`) over `git ls-files` (lockfile excluded). Keeps private product and domain names out of ported code without publishing the list. On fork pull requests, which get no secrets, the job is skipped with a notice; it runs on every push to `main` and before publish |

`.github/workflows/nightly.yml` is created in Group 12.

### Group 2: `@narada/protocol`

| File | Action | What and why |
|---|---|---|
| `packages/protocol/server/openapi.yaml`, `openapi-admin.yaml`, `errors.json` | Create | Pinned copies of the server's `docs/openapi.yaml`, `docs/openapi-admin.yaml` and `docs/protocol/errors.json`: only the files that feed generation |
| `packages/protocol/server/server-version.json` | Create | `{ "commit": "<sha>", "feature_level": 5, "min_commit": "<sha>", "min_feature_level": 4 }`: the pinned server commit and the minimum server commit with their feature levels |
| `packages/protocol/scripts/update.ts` | Create | `pnpm protocol:update <commit>`: copies the files from a server checkout at that commit |
| `packages/protocol/scripts/generate.ts` | Create | openapi-typescript for both OpenAPI files (admin types are used only by `tools/server` and the demo host); `errors.ts` maps each code to `{ status, action }` from `client_action`; the `RoomEvent` union is built by hand from `components.schemas.RoomEvent.allOf[*]`, mapping `if.properties.type.const` to `then.properties.payload.$ref`, plus an unknown member `{ type: string & {}; payload: unknown }` (openapi-typescript ignores `if`/`then`). Also emits `ATTACHMENTS_MAX = 10` from `AllocateUploadsRequest.files.maxItems` |
| `packages/protocol/src/generated/*.ts` | Create (generated, committed) | Types the core imports |
| `packages/protocol/src/index.ts` | Create | Re-exports plus `MIN_FEATURE_LEVEL = 4` |
| `packages/protocol/test/generate.test.ts` | Create | All 12 event types of `realtime.md` appear in the union; `min_feature_level === MIN_FEATURE_LEVEL` and `feature_level >= MIN_FEATURE_LEVEL` |
| `.github/workflows/ci.yml` | Modify | `protocol-drift` job: check out the server repository at the pinned server commit, compare the pinned contract files, regenerate, fail on any diff. The server repository is public, so the job uses `actions/checkout` (`repository:` from the `NARADA_SERVER_REPO` workflow variable, `path: .server`, `ref:` the pinned commit) with no token |
| `.github/workflows/protocol-weekly.yml` | Create | Weekly job: compare the pinned contract files with the server's `main` and open an issue when they differ |

`min_commit` is the first server commit whose `server_json.ex` has `@feature_level 4`: `git log --reverse --format=%H -S'@feature_level 4' -- server/lib/narada_web/controllers/server_json.ex | head -1`.

### Group 3: Store interface, web store, store conformance suite

| File | Action | What and why |
|---|---|---|
| `packages/core/src/adapter.ts` | Create | `RuntimeAdapter`, `WebSocketLike`, `FileAccess`, `PickedFile`, `KeptFile`, `UploadBody`, `TabCoordinator`, `TabMessage` and `Subscribable`, as in Runtime adapter interface |
| `packages/core/src/store/types.ts` | Create | `Store`, `ReadTx`, `WriteTx`, the flat ASCII key rules and key comparison, and the Store schema types as in Store |
| `packages/core/src/store/schema.ts` | Create | The tables and indexes of the Store schema section (`rooms.local` with `cursor`, `range_start`, `range_end`; the `[room_id, sender_id, client_message_id]` index), including the derived index columns (`archived_key`, `activity_key`, `target_key`), and `StoreSchema` with one `VersionDef`, version 1 (see Store schema, "Upgrades") |
| `packages/core/src/store/memory.ts` | Create | In-memory store for unit tests only (not exposed to apps) |
| `packages/core/src/store/encoding.ts` | Create | The order-preserving key encoding the SQL adapters share. Each key and index column stores a type-tagged string whose binary order matches IndexedDB key order (numbers, then strings, then arrays). Number: `"1"` + 16 lowercase hex digits of its IEEE-754 bits, with the sign bit flipped for non-negative numbers and all bits flipped for negative ones. String: `"3"` + the string. Array: `"5"` + its encoded elements joined by `"\u0001"`. Columns use `COLLATE BINARY`. An index value that is missing, `null` or not a valid key is stored as NULL, so the row is left out of that index. Strings in keys are ASCII without `\u0000` or `\u0001`; ids are UUIDs or decimal digit strings |
| `packages/core/src/store/upgrade.ts` | Create | Runs the upgrade steps for versions N+1 to M in order, including `clearCache` and outbox row transforms (see Store schema, "Upgrades"); exports `runSteps(tx: WriteTx, from, to)`. Dexie calls it from each `version(v).upgrade()` through a `WriteTx` wrapper over Dexie's upgrade transaction; the SQL mapping calls it inside its migration transaction. Rollback rule: when `adapter.probeStore(name)` reports a stored version newer than the code's, the store is not opened for upgrade; if its outbox is empty, the database is deleted and recreated, otherwise `store_too_new`. The stored version is also written to `meta.schema_version` (a persistent-group key) on every open and compared explicitly; Dexie's `VersionError` is a second path only (Dexie 4 can open a database whose stored version is higher). `store_too_new` is also the code every adapter raises for a newer `StoreSchema.version` |
| `packages/web/src/store.ts` | Create | Exports `openDexieStore(name, schema)`. Dexie mapping: database named by the storage key; `VersionError` mapped to `store_too_new`; each `VersionDef` → `version(v).stores()` and `.upgrade()` (which calls `runSteps`); `write` is a Dexie `rw` transaction over the named tables; Blob values stored as-is; `navigator.storage.persist()` at start. Also exports `probeStore(name)`, which returns null when `Dexie.exists(name)` is false and otherwise opens `new Dexie(name)` with no version declared (Dexie's dynamic mode opens the installed schema without upgrading), reads `meta.schema_version` and `outbox.count()`, and closes; and `deleteStore(name)`, which is `Dexie.delete(name)` and, if another connection blocks the deletion, writes the pending-wipe flag in `localStorage` under the storage key so that `openStore` finishes the wipe on the next start (see Client lifecycle, `logout()`) |
| `packages/adapter-tests/src/host.ts` | Create | `SuiteHost { test(name: string, fn: () => Promise<void>): void }`, with a small `assert.ts` (throws on failure) |
| `packages/adapter-tests/src/{vitest,plain}.ts` | Create | Bindings of `SuiteHost`: `vitest.ts` maps to Vitest `test`; `plain.ts` is a sequential runner returning `{ name, ok, error? }[]`, used by the native scenarios screen and NitroUI harnesses |
| `packages/adapter-tests/src/store-suite.ts` | Create | `storeSuite(h: SuiteHost, open: (name: string, schema: StoreSchema) => Promise<Store>, opts: { probe?: RuntimeAdapter["probeStore"] })`. Atomic commit and rollback; awaiting a non-transaction promise fails (IndexedDB engines only); mixed-key ordering; ranges with limit and reverse; reopen; a reader never sees uncommitted rows; a schema version bump adds an index and keeps rows; a row whose index value is missing, `null` or not a valid key is left out of that index; a stored `StoreSchema.version` higher than the code's gives `store_too_new`; `count` with and without a range; the key encoding round trip and ordering; Blob round trip (web, where the engine stores Blobs) |
| `packages/core/test/store/*.test.ts`, `packages/web/test/store.test.ts` | Create | Run the suite on the memory store and on Dexie (fake-indexeddb); upgrade and rollback tests. Group 3 runs `storeSuite` with `(name, schema) => openDexieStore(name, schema)` directly, since `webAdapter` lands in Group 10 |

### Group 4: Client shell, HTTP and errors

| File | Action | What and why |
|---|---|---|
| `packages/core/src/client.ts` | Create | `createClient`, `start`, `stop` (state `stopped`), `logout`, `resetLocalData`, the state machine (`starting` … `reload`, the table in Client lifecycle), the two-phase start with the scheduler starting after the ticket call, and `logout()` with its revoke timeout, the wipe and `{ revoked, wiped, discardedWrites }`. Defines the internal `Service { start(ctx: ClientContext): void; stop(): Promise<void> }` and `ClientContext` (store, http, log, adapter, server info, `setState`). The client starts services in registration order and stops them in reverse. Later groups register Connection (5), Sync (7), Timelines (8), Scheduler and actions (9), Coordinator (10), live queries (11) |
| `packages/core/src/http.ts` | Create | Fetch wrapper: token, single-flight refresh, one forced refresh on `unauthorized`, `getToken` failure treated as a network error, error object parsing, fallback by status, `Retry-After` (see HTTP, errors and logging); logs the response's `x-request-id` with every failed call |
| `packages/core/src/errors.ts` | Create | `NaradaError` (code, action, details, status) and the SDK errors `server_too_old`, `not_supported`, `limit_exceeded`, `not_editable`, `store_too_new`, `storage_full`, `attachment_missing`, `dependency_failed`, `leader_unavailable`, `user_mismatch`. SDK-raised errors carry `action: "give_up"` except `leader_unavailable` and `storage_full` (`retry_backoff`). `details` shapes: `limit_exceeded` → `{ limit: string; value: number }`, `user_mismatch` → `{ expected, actual }`, `server_too_old` → `{ featureLevel }` |
| `packages/core/src/server-info.ts` | Create | `GET /server`, feature-level check, limits and `features`, cached in `meta.server`; `limits.rate_limits` parsed leniently (unknown classes ignored) |
| `packages/core/src/device.ts` | Create | `installation_id` creation; `device_revoked` handling: confirm with `PUT /devices/current` before treating the device as revoked. `PUT /devices/current` when `meta.device_id` is missing, and once when the ticket call returns `device_revoked`: a 200 writes the returned `id` to `meta.device_id` and the ticket call is retried once (a server whose database was reset gets here); a second `device_revoked` (the PUT itself refuses a revoked installation) runs the wipe. `platform` is `web`, `ios` or `android` |
| `packages/core/src/identity.ts` | Create | Compares the JWT `sub` of every `getToken` result, and the ticket reply's `subject`, with `options.user` (mismatch raises `user_mismatch`); updates `meta.user_id`, with a log line, when a ticket reply has a different `user_id` |
| `packages/core/src/log.ts` | Create | Namespaced logger with the redactor, `logLevel` and the `logger` option |
| `packages/core/src/storage-key.ts` | Create | The storage key (see Client lifecycle) |
| `packages/core/src/{hash,md5}.ts` | Create | A small pure-JS incremental SHA-256 and MD5 (lowercase hex), because Hermes (React Native's JavaScript engine) and NitroUI have no `crypto.subtle` and Web Crypto has no MD5 (the React Native adapter also uses it for chunked file hashing) |
| `.size-limit.json` | Modify | Adds the `@narada/core` entry |
| `packages/core/test/{http,client,server-info,device,log,storage-key,hash,md5,identity}.test.ts` | Create | Unit tests with a fake fetch. Cases: single-flight token refresh; one forced refresh on `unauthorized`, then `signed_out`; a `getToken` rejection treated as offline; catalog fallback by status; `device_revoked` → PUT → retry, and the second `device_revoked` wipe; `user_mismatch` from the JWT and from the ticket's `subject`; `server_too_old` sets `blocked` and keeps the outbox; the `logout()` result for a revoke timeout, a blocked delete and discarded writes; storage-key normalization vectors (trailing slash, default port, case) |

### Group 5: Connection, socket adapters, socket conformance suite

| File | Action | What and why |
|---|---|---|
| `packages/core/src/connection.ts` | Create | phoenix.js `Socket` with the adapter transport; ticket fetched before each `connect()` and returned by a synchronous `authToken`; phoenix.js reconnect disabled in favor of the core's backoff (see Connection); the ticket call sends `{device_id}` and the socket URL is the ticket's `socket_url`; the close-1009 rule (see Connection); a 1007 close is logged at error level; app-state handling (React Native and NitroUI close the socket in the background after `RuntimeAdapter.backgroundSocketCloseMs`, which they set to 30000 and the web omits) |
| `packages/core/src/channels.ts` | Create | Always joins the inbox and presence channels; room channels by view count with a linger after the last view (see Connection); joins beyond the cap wait in a list ordered by most recently mounted and take the next freed slot; on `room_not_found` or `forbidden`, the room is treated as removed |
| `packages/web/src/socket.ts` | Create | Browser `WebSocket` as `WebSocketLike` |
| `packages/adapter-tests/src/proxy.ts` | Create | The published types `Match`, `Rule` and `ProxyControl`, shown below; `@narada/test-proxy` implements them |
| `packages/adapter-tests/src/socket-suite.ts` | Create | `socketSuite(h: SuiteHost, ctx: { WebSocket: WebSocketLike; getTicket(): Promise<{ ticket: string; socket_url: string }>; proxy: ProxyControl })`. A real ticket reaches the server through the subprotocol and is accepted; close codes reported: 1000 from proxy rule `cut` with `code: 1000` (a clean close frame), 1006 from `cut` with no close frame, 1009 from a frame over `socket_max_frame_bytes`; send order kept; binary frames dropped, using the proxy rule `inject_binary` (one binary frame to each open client socket) |
| `packages/core/test/{connection,channels}.test.ts` | Create | Backoff and its reset, stop on `device_revoked`, channel cap and linger |

```ts
type Match = { method?: string; path: string };   // path is a prefix
type Rule =
  | { type: "drop_response"; match: Match }
  | { type: "hold_events"; roomId: string }      // released by removing the rule; held frames are dropped
  | { type: "cut"; code?: number }               // closes every connection; with no code, no close frame (1006)
  | { type: "delay"; match: Match; ms: number }
  | { type: "respond"; match: Match; status: number; body: unknown }
  | { type: "fail_ticket"; code: string }        // answers the next ticket call with the catalog status and error body for `code`
  | { type: "refuse_upgrade" }
  | { type: "inject_binary" };                   // sends one binary frame to each open client socket
interface ProxyControl {
  add(rule: Rule): Promise<string>;   // rule id
  remove(id: string): Promise<void>;
  clear(): Promise<void>;
  stats(): Promise<{ upgrades: number }>;   // used by the scenarios' "socket went through the proxy" self-check
}
```

Group 5 adds the socket suite; it first runs in Group 6's `integration` job.

### Group 6: Test server and proxy in CI

| File | Action | What and why |
|---|---|---|
| `tools/server/compose.override.yaml` | Create | Ports: server 4000 and S3 8333 (fixed by `compose.yaml`), proxy 4100 (control API 4101), runner and token server 7357. Sets `NARADA_PUBLIC_URL=http://localhost:4100` (so `socket_url` goes through the proxy), `NARADA_S3_PUBLIC_ENDPOINT=http://localhost:8333` (Android reaches both through `adb reverse`), and `NARADA_ALLOWED_ORIGINS=http://localhost:4173,http://localhost:5173` (the Playwright host page and the demo; without it every browser preflight gets 403). Default rate limits. The override is checked against both the pinned and minimum server commits' Compose files |
| `tools/server/seed.ts` | Create | The single seed script. Users exist once they are room members (there is no create-user route). Each run uses a unique subject prefix (`run-<8 hex>-`), so hosts never share users or hit the per-user `socket_ticket` limit (30/min). Creates: `alice` (client under test), `bob` (peer), `carol`; a direct room `dm-ab` and a group `g1` (all three) through `PUT /admin/v1/rooms/by-key/{external_key}`, which makes re-runs idempotent; and for the cold-start scenario `cold` with 1,000 rooms. Sets the bucket CORS rule with a SigV4-signed `PUT http://localhost:8333/narada?cors` (`curl --aws-sigv4`, the same call as the server's `createbucket` service, with the S3 credentials read from `server/compose.yaml` at run time), allowing `GET` and `PUT` from the allowed origins with header `*`. Reads `NARADA_ADMIN_KEY` from the environment (CI sets it from `SMOKE_ADMIN_KEY` in `server/compose.smoke.yaml`). Writes `{ prefix, users: { alice, bob, carol, cold }, rooms: { dm, group, coldRooms } }` to `tools/server/.seed.json` (gitignored); the runner reads it and passes subjects and room ids to hosts in the `create` and action args |
| `tools/server/tokens.ts` | Create | Exports `mintToken(subject)`, which mints user tokens through the admin `POST /admin/v1/tokens` (enabled by `NARADA_ADMIN_TOKEN_MINT` in `server/compose.yaml`). Every host's `getToken` calls `GET /token?subject=` on port 7357, so the admin key stays out of the hosts. (The demo host keeps its own HS256 signing, as the reference for real hosts.) |
| `tools/server/token-server.ts` | Create | Serves `GET /token?subject=` on 7357 with `mintToken`; the Group 6 `integration` job starts it for the socket suite. Group 12's runner imports both `tokens.ts` and this server's route and serves the same route on its own 7357 listener |
| `packages/test-proxy/src/{http,ws,rules,control}.ts` | Create | Forwarding proxy implementing `Rule` and `ProxyControl` from `packages/adapter-tests/src/proxy.ts` (the table under Testing, "Proxy and setups"). Listens on 4100 and forwards to `localhost:4000`; control API on 4101 (`POST /rules` with a `Rule` → `{ id }`, `DELETE /rules/{id}`, `DELETE /rules`, `GET /stats`, `GET /health`). The `integration` job starts it with `pnpm --filter @narada/test-proxy start &` after `docker compose up` and waits for `/health` |
| `packages/test-proxy/test/proxy.test.ts` | Create | Each rule against the real server |
| `.github/workflows/ci.yml` | Modify | `integration` job starts the compose stack with `docker compose -f .server/server/compose.yaml -f .server/server/compose.smoke.yaml -f tools/server/compose.override.yaml up -d narada` (override last; only `narada` and its dependencies start), then starts the proxy and the token server (`tools/server/token-server.ts`); the socket suite runs here, and the job's preflight check (an S3 `PUT` preflight from `http://localhost:4173`) confirms SeaweedFS applied the CORS rule. CI reads `NARADA_HS256_SECRET` and `SMOKE_ADMIN_KEY` from the checked-out server Compose files at run time (`yq`), never as literals in a workflow file (gitleaks would flag them) |

### Group 7: Sync engine

| File | Action | What and why |
|---|---|---|
| `packages/core/src/sync.ts` | Create | The six steps, tombstones with their version rules, `message_hides` and `message.hidden`, `full_resync` drop (messages, range and cursors dropped), the incremental `/sync` after the last snapshot page, `sync_cursor_expired` restart, version rule shared with live pushes. A snapshot's page cursors and the set of listed room ids live in memory only; a restart starts the snapshot again. After the last page, rooms missing from the set are deleted (no tombstones) and the final cursor is saved, in one transaction |
| `packages/core/test/sync.test.ts` | Create | Paging, live and paged updates in either order, tombstones (older updates ignored, removal deletes messages and clears the range, a newer version clears the tombstone), hides applied, full resync keeps the outbox and `hidden_messages` |

### Group 8: Timelines

Splits into two pull requests: apply and replay (8a), the cached range and `loadOlder` (8b).

| File | Action | What and why |
|---|---|---|
| `packages/core/src/timeline/apply.ts` | Create | One function per room event type writing message rows and the stored `Room` (`policy.frozen`, `policy.send_until`); applies a message event only when its `revision` is newer than the stored one, which makes replays idempotent; only `message.created` and history or replay pages insert rows, other events update existing rows only; events for hidden messages skipped; unknown types advance the cursor |
| `packages/core/src/timeline/timeline.ts` | Create | Cursor, live buffer, replay paging, `catchUp(room)` after every join, the first-open path, the large-gap drop, `cursor_below_floor` and `cursor_after_high_water` (drop cached messages and reopen); limits as in Timelines |
| `packages/core/src/timeline/range.ts` | Create | The single cached range per room (`range_start`, `range_end` in `rooms.local`): set on first open, advances `range_end` when the next event (sequence number = cursor + 1) is applied, drop on a large gap, `loadOlder` lowering `range_start` |
| `packages/core/src/receipts.ts` | Create | Delivered receipts coalesced per room, sent only on a joined room channel (see Timelines) |
| `packages/core/test/timeline/*.test.ts` | Create | Out-of-order and duplicate events, gap replay, a large gap drops the room's cached messages and loads the newest page, `loadOlder` extends the range, a live edit of a message outside the cached range creates no row, hidden messages skipped |

### Group 9: Outbox

Splits into two pull requests: entries and scheduler (9a), attachments (9b).

| File | Action | What and why |
|---|---|---|
| `packages/core/src/outbox/entries.ts` | Create | The write rules table (rewrite queued send, cancel on delete, replacement rules for the latest-wins kinds by entry status, hide collapse, `room_hide` depending on the room's earlier sends) and the per-kind payload types; repeated hides collapse into one entry (see Outbox, "Writing an entry") |
| `packages/core/src/outbox/scheduler.ts` | Create | Readiness, per-room send order (oldest unfinished send first, enforced here and not by `depends_on`; a send that is uploading does not hold later sends), requests in flight, backoff, the retry limit (see Outbox, "Running entries"), `sending` → `queued` on start, deletion of `done` rows once nothing depends on them (a `done` send also waits for the cursor) |
| `packages/core/src/outbox/run.ts` | Create | One function per kind making the call in the route table with its `op_id` (read, hide and room kinds send none); result and status change in one transaction; the send's HTTP response and the live `message.created` (own `sender_id` and `client_message_id`) both complete it, the second as a no-op |
| `packages/core/src/outbox/errors.ts` | Create | Catalog action → outbox behavior table, with the per-code `refetch` rules (`message_deleted` on `hide_message` counts as done) |
| `packages/core/src/outbox/uploads.ts` | Create | The upload rule (see Outbox, "Attachments"): hashing once through `FileAccess.hash` and storing the hashes with the kept file; one allocate call per send; any failure or restart starts the file over from the kept copy (allocate, PUT, complete); cancel on delete; `not_supported` when attachments are off; raises `storage_full` when the copy cannot be stored; `files.keep` returns the `KeptFile` and the core writes the `outbox_files` row in the same transaction as the entry (on the web the `KeptFile` is the Blob; native it is a path) |
| `packages/core/src/limits.ts` | Create | Pre-send checks against `/server` limits: body length (Unicode code points, measured after `encode`), `custom` size (UTF-8 bytes of the compact JSON), attachment sizes (1 byte to `upload_max_bytes`), and type (`upload_allowed_types`: `["*"]` allows any; otherwise an exact lower-cased `type/subtype` match). The attachment count limit is the contract's `ATTACHMENTS_MAX` (10), not a `/server` value. Skipped when no `/server` reply is cached. Raises `limit_exceeded` |
| `packages/core/src/actions.ts` | Create | The actions behind `useSend` and `useRoom` (signatures in the Public API table) and `Message.retry()`/`discard()`. Key resolution: a `c:` key resolves to `target.send_op_id` while its send is unfinished, otherwise to the stored row's `message_id`; an `id:` key resolves to `message_id`. Sequence: (1) a read transaction resolves the key and reads the message state (`not_editable` for an edit of a failed send); (2) `limits.ts`; (3) for attachments, `files.keep` outside any transaction (hashing happens later in `uploads.ts`, before the first allocation); (4) one write transaction re-checks the state and applies the `entries.ts` write rules, writing the entry and its `outbox_files` rows; (5) on any failure after `keep`, `files.remove(kept)`. The returned promise resolves when step 4 commits. Registered as a service in `client.ts` (9a) |
| `packages/core/src/codec.ts` | Create | `Codec` and `CodecContext` interfaces and the identity codec |
| `packages/core/test/outbox/*.test.ts` | Create | Every row of the write rules table and the catalog action table, key resolution, dependency chains, retry and discard, the fold-into-queued case (an edit of a queued send rewrites it), a failed send offering only retry and discard, the retry limit; pull request 9b tests uploads against a fake `FileAccess` (the web one lands in Group 10) |

### Group 10: Leader tab

| File | Action | What and why |
|---|---|---|
| `packages/web/src/tabs.ts` | Create | Web Locks leader, lock `<key>:leader`, BroadcastChannel `<key>:bus` and the messages of the Bus messages table (each with `v: 1` and `from`), the optional `takeover` message, then `steal: true` if the leader does not release within 5 s, single-tab fallback |
| `packages/core/src/coordinator.ts` | Create | Starts or stops `Connection`, sync, timelines and scheduler on leadership change; connection state broadcast |
| `packages/core/src/follower.ts` | Create | Follower behaviors: view requests (`room:view`, only while visible), socket requests to the leader with a timeout (`leader_unavailable`), read-only HTTP calls (`loadOlder` pages, attachment URLs) written in the follower's own transaction |
| `packages/web/src/files.ts` | Create | `FileAccess` for the web: `keep` returns the picked `File` as a Blob (or its bytes and type where a probe write shows IndexedDB refuses Blobs; `open` and `hash` accept both), which the core stores in `outbox_files` with the entry (`storage_full` on `QuotaExceededError`); `hash` runs in a Worker |
| `packages/web/src/hash.worker.ts` | Create | Reads the kept Blob in 1 MiB chunks and feeds the core's incremental SHA-256 and MD5. Built as a separate tsdown entry and loaded with `new Worker(new URL("./hash.worker.js", import.meta.url), { type: "module" })`; when a Worker can't be created, the same chunked hashing runs on the main thread with a yield between chunks |
| `packages/web/src/{app-state,upload}.ts` | Create | `appState` from `visibilitychange`; `upload` with `XMLHttpRequest` and progress |
| `packages/web/src/index.ts` | Create | `webAdapter({ name? })`, with `randomUUID` from `crypto.randomUUID` |
| `.size-limit.json` | Modify | Adds the `@narada/web` entry |
| `packages/web/test/tabs.test.ts`, `packages/web/test/files.test.ts` | Create | Election, handoff, `versionchange`, a message with a higher `v` shows `reload`, follower request timeout, hidden leader takeover; `files.ts`, the worker fallback and `upload.ts` |

### Group 11: Live queries and hooks

| File | Action | What and why |
|---|---|---|
| `packages/core/src/types.ts` | Create | The public types: `Message` (as in Public API), `InboxRoom`, `RoomView`, `Member`, `Attachment`, `AttachmentStatus` (`loading \| ready \| expired \| error`), `PresenceStatus`, `ConnectionState`. Each maps the protocol's schema of the same name to camelCase and drops sequence numbers, cursors and revisions (Goal 3), plus the derived fields the hook table names (preview, unread count, muted, archived). `RoomView.permissions` is the server's effective `policy.permissions` (`send`, `react`, `hide_message`, `hide_room`, `mute`, `archive`, `leave`, `remove_member`) in camelCase, with `send` and `react` also false once `send_until` has passed (the server already folds `frozen` and `send_blocked` in). `canUpload` is `permissions.send && features.attachments.enabled`. Edit and delete are per message: `Message.canEdit` and `Message.canDelete` are true for the user's own sent messages when `edit_own` / `delete_own` is `true`, or a window in seconds not yet passed since `createdAt` |
| `packages/core/src/live/{bus,queries}.ts` | Create | Change notices after commit; snapshot queries for inbox (with previews), room, messages (store pages up to `range_end` merged with pending sends, hidden messages left out), message, typing, presence, attachment URLs, connection; decode cache by message id and revision |
| `packages/core/src/presence.ts` | Create | Presence and typing rules (union of user ids from mounted hooks, debounced queries, intent conflicts, typing expiry and throttle); sends `activity:set idle` on `appState` change (see Presence and typing) |
| `packages/core/src/attachments.ts` | Create | `GET /attachments/{attachment_id}/download` with the URL kept in memory, `refresh()`, a concurrency limit on fetches for attachments on screen (see Showing attachments) |
| `packages/core/src/inspector.ts` | Create | `inspect()`: connection state, each room's cursor against its high-water sequence number, outbox entries with attempts and last error, the `navigator.storage.persist()` result (web) |
| `packages/react/src/{provider,hooks}.tsx` | Create | `NaradaProvider` and the ten hooks over `useSyncExternalStore` |
| `packages/react/src/thread/{group,days,reply,drafts}.ts` | Create | Implemented from the rules under UI kits (grouping, day separators, reply snippets: the first line of the decoded text, cut to 100 code points with an ellipsis; an attachment-only message shows its first file name) and the in-memory draft store. The maintainer may port the private apps' code, but the listed tests are the contract |
| `.size-limit.json` | Modify | Adds the `@narada/react` entry |
| `packages/core/test/{live,presence,attachments,inspector}.test.ts` | Create | Live: preview rule, pending sends merged into `messages`, hidden messages left out, decode cache by id and revision. Presence: union, 500 ms debounce, batching above `presence_query_max_user_ids`, typing expiry and throttle, intent conflict. Attachments: download URL refreshed 60 s before `expires_at`, `refresh()`, at most 4 fetches at once. Inspector: shape |
| `packages/react/test/thread.test.ts` | Create | Grouping by sender and time gap, day separators across midnight and time zones, corner rules, reply snippet cut at 100 code points and the attachment-only case, draft store per room |
| `packages/react/test/*.test.tsx` | Create | Hooks under `@testing-library/react` with jsdom |

### Group 12: Scenarios and browser runs

| File | Action | What and why |
|---|---|---|
| `packages/scenarios/src/protocol.ts` | Create | The host actions: `create { user }`, `start`, `stop`, `restart`, `send { room, text, attachments? }`, `edit { key, text }`, `remove { key }`, `react { key, emoji, on }`, `markRead { room }`, `loadOlder { room }`, `read { query, args }` (current value of a live query: `inbox`, `messages`, `message`, `connection`, `outbox`), `waitFor { query, args, until, timeoutMs }` (`until` names a predicate in `packages/scenarios/src/predicates.ts`), `inspect`. Hosts answer `{ step, ok, value?, error? }` as in Testing, "Hosts" |
| `packages/scenarios/src/{runner,host}.ts` | Create | Runner, proxy control, the runner-host protocol (see Testing, "Hosts"; per-host restart), the peer client in Node, the self-check that the socket passed through the proxy, result reporting. For a native host, the runner itself runs `maestro test apps/demo-native/.maestro/restart.yaml` (`stopApp`, `launchApp`) and waits for the host to reconnect |
| `packages/scenarios/src/checks/*.ts` | Create | The nine checks of Goal 1, one file each |
| `packages/scenarios/src/extra/{cold-start-1000,follower-edit,first-render,websocket-refused,hidden-leader}.ts` | Create | The scenarios listed under Testing, "Scenarios beyond the nine checks" |
| `packages/core/src/testing.ts` | Create | The `@narada/core/testing` subpath export: `createTestClient(options, { schema })` lets a scenario host open the test-only `schema-v2`. Internal, not covered by the public export snapshot, documented as unstable |
| `packages/scenarios/src/schema-v2.ts` | Create | Release 1a's test-only store version 2 |
| `packages/scenarios/scripts/dump-fixture.ts` | Create | Writes JSON row dumps per table from a store written by the current writer |
| `packages/scenarios/fixtures/outbox-v1.json` | Create | JSON row dumps per table, loaded through the adapter, for "Upgrade": from version 1's writer; the test-only version 2 upgrades it; from 0.2.0 on, the previous release's fixture |
| `packages/scenarios/browser/{index.html,host.ts}` | Create | The Playwright host page, bundled by Vite and served by `vite preview` on port 4173 |
| `packages/scenarios/test/node.test.ts` | Create | All scenarios in Node (fake-indexeddb, `ws`) |
| `packages/scenarios/playwright/*.spec.ts`, `playwright.config.ts` | Create | Same scenarios in Chromium, Firefox, WebKit; two-tab handoff, closing and crashing the leader page, a hidden leader |
| `.github/workflows/ci.yml` | Modify | `scenarios-node` and `scenarios-web` jobs |
| `.github/workflows/nightly.yml` | Create | Web scenarios (Node and Playwright) against the minimum server commit |

### Group 13: Web UI kit

| File | Action | What and why |
|---|---|---|
| `packages/ui-web/src/theme/*` | Create | Token object (colors, radii, spacing, type), light and dark defaults. `NaradaThemeProvider` sets the tokens as CSS custom properties on its wrapper element; components use them from a shipped `@narada/ui-web/styles.css`, which the app imports once. No CSS-in-JS dependency |
| `packages/ui-web/src/components/*.tsx` | Create | The component list of the UI kits section, each with its slot; motion tokens that honor the reduced-motion setting (see UI kits); images from the URL `useAttachment` returns, with the media viewer's `refresh()` on an expired URL |
| `packages/ui-web/test/*.test.tsx` | Create | Rendering, slots, keyboard (Enter to send; Escape closes the media viewer and cancels a reply), grouping and corner rules, anchoring when older pages load |

### Group 14: Demo host, web demo, release 0.1.0

Needs the `@narada` npm organization registered first.

| File | Action | What and why |
|---|---|---|
| `apps/demo-host/src/{index,signin,jwt,admin}.ts` | Create | Hono server with name sign-in (`signin.ts`, with a header comment marking what a real host must replace), its own JWT signing (the reference for real hosts), rooms through the admin API, seeding through `tools/server/seed.ts`. Routes: `POST /api/signin { name }` → `{ subject, session, token, expiresAt }`; `GET /api/token` with `Authorization: Demo <session>` → `{ token, expiresAt }` (5-minute JWTs, which also exercises refresh); `POST /api/rooms { name, members }` → `{ roomId }` through the admin API. Signs with `jose`, HS256, claims `sub`, `iat`, `exp` (plus `iss`/`aud` only when the server sets them). Listens on 127.0.0.1 unless `DEMO_HOST_INSECURE=1`; refuses production mode; reads `NARADA_HS256_SECRET` and `NARADA_ADMIN_KEY` from the environment (CI sets it as in `tools/server/seed.ts`; both secrets come from the checked-out server Compose files, see Group 6) |
| `apps/demo-web/*` | Create | Vite app using `@narada/web` and `@narada/ui-web`, with an inspector panel built on `client.inspect()` |
| `examples/minimal-web/*` | Create | The Goal 8 integration (at most 30 lines of app code); CI counts its lines with `scripts/count-app-lines.ts` |
| `.github/workflows/ci.yml` | Modify | Adds a `demo-e2e` job (demo host, Vite preview and Playwright on `apps/demo-web/e2e`) and the app-line count step (`scripts/count-app-lines.ts`, created in Group 1) |
| `apps/demo-web/e2e/*.spec.ts` | Create | Goal 9 flows on the web |
| `packages/scenarios/fixtures/outbox-v1.json` | Modify | Re-run `dump-fixture.ts` on the release commit and commit `outbox-v1.json` if it changed; it is the fixture that 0.2.0's "Upgrade" test loads |
| `.changeset/initial.md` | Create | Version 0.1.0 of `@narada/protocol`, `@narada/core`, `@narada/web`, `@narada/react`, `@narada/ui-web`, `@narada/adapter-tests` |

### Group 15: React Native adapter

| File | Action | What and why |
|---|---|---|
| `packages/core/src/store/sql.ts` | Create | The SQL mapping: JSON row plus key and index columns, DDL per `VersionDef` (`CREATE TABLE`, `ALTER TABLE … ADD COLUMN` with a backfill from the JSON for an added index, `CREATE INDEX`); version in `PRAGMA user_version`; `BEGIN IMMEDIATE`; one connection and one async queue. Behind `SqlDriver { exec(sql, params): Promise<number>; query(sql, params): Promise<Row[]>; begin(); commit(); rollback(); open(name); close(); exists(name); remove(name) }`. Key and index columns use `packages/core/src/store/encoding.ts`; range queries exclude NULL index columns. `probeStore` opens the file only if `driver.exists(name)`, reads `PRAGMA user_version` and `SELECT count(*) FROM outbox`, and closes; `deleteStore` closes and calls `driver.remove(name)` |
| `packages/react-native/src/sqlite-driver.ts` | Create | `SqlDriver` over expo-sqlite (`remove` uses `deleteDatabaseAsync`); the other drivers are `packages/nitro/src/sqlite-driver.ts` (Group 20) and a better-sqlite3 driver in the test below |
| `packages/react-native/src/socket.ts` | Create | React Native `WebSocket` as `WebSocketLike` |
| `packages/react-native/src/store.ts` | Create | The store over `sql.ts` and the expo-sqlite driver, optional SQLCipher key |
| `packages/react-native/src/app-state.ts` | Create | `AppState`, closing the socket in the background |
| `packages/react-native/src/files.ts` | Create | Copies with the `expo-file-system` `File`/`Paths` API into `Paths.document/narada-outbox/` on both platforms; uploads with `createUploadTask` and MD5 with `getInfoAsync(uri, { md5: true })` from `expo-file-system/legacy`; SHA-256 in 256 KB chunks with the core's hash (see Other adapter fields) |
| `packages/react-native/src/index.ts` | Create | `reactNativeAdapter({ name?, encryptionKey? })` (SQLCipher key), `platform` `ios`/`android`, `randomUUID` from `expo-crypto`, `backgroundSocketCloseMs: 30000`; `clearMediaCache` implemented with `expo-image`'s `Image.clearDiskCache()` (`expo-image` is a peer dependency of `@narada/react-native`) |
| `packages/core/test/store/sql.test.ts` | Create | SQL mapping unit tests in Node with a better-sqlite3 `SqlDriver` standing in for expo-sqlite; runs `storeSuite`, including that a reader never sees uncommitted rows |
| `packages/react-native/test/{files,app-state}.test.ts` | Create | With mocked Expo modules: copy location and deletion, MD5 + chunked SHA-256 result, background close after `backgroundSocketCloseMs` |

### Group 16: Native UI kit

| File | Action | What and why |
|---|---|---|
| `packages/ui-native/src/theme/*`, `packages/ui-native/src/components/*.tsx` | Create | Same component list and tokens as the web kit; list and composer ported from private app C; media viewer from private app B; images through `expo-image` with `cacheKey` set to the attachment id |
| `packages/ui-native/test/*.test.tsx` | Create | Render and slot tests with `@testing-library/react-native` |

### Group 17: Native demo and native scenario runs

| File | Action | What and why |
|---|---|---|
| `apps/demo-native/*` | Create | Expo Router dev build (iOS and Android) built on `@narada/ui-native` |
| `apps/demo-native/.maestro/*.yaml` | Create | Goal 9 flows; kill and relaunch (`stopApp`, `launchApp`) for "Offline send" and "Upgrade" |
| `apps/demo-native/scenarios/Screen.tsx` | Create | The scenarios screen: runs `packages/scenarios` and both conformance suites and reports to the runner over the runner-host protocol. Restart: `DevSettings.reload()` for fast loops; "Offline send" and "Upgrade" use a full kill and relaunch through Maestro, run by the runner |
| `apps/demo-native/app/__scenarios.tsx`, `apps/demo-native/app.config.ts` | Create | The route file renders `Screen.tsx` only when `process.env.EXPO_PUBLIC_VARIANT === "scenarios"` (else it redirects home), so production bundles drop it as dead code; `app.config.ts` sets the variant. CI checks the release bundle doesn't contain the runner's code |
| `tools/server/macos-native.sh` | Create | Starts the server natively for the iOS jobs, because GitHub's macOS runners have no Docker: Postgres and SeaweedFS from Homebrew, Erlang and Elixir from the server's `.tool-versions` through `mise`, and a `mix release` cached by server commit. It starts them with the same environment as the Compose files (read from them with `yq`) plus the override's values |
| `.github/workflows/native.yml` | Create | The native tiers of Testing, "CI" (Android per pull request; iOS nightly and before every release). Android on the Linux KVM runner with `reactivecircus/android-emulator-runner` (API 35, x86_64): `EXPO_PUBLIC_VARIANT=scenarios npx expo prebuild` and `./gradlew assembleRelease`, then `adb reverse` for 4100, 4101, 7357 and 8333. iOS: `expo prebuild` and `xcodebuild` for the simulator, with the server from `tools/server/macos-native.sh` |

### Group 18: Release 0.2.0

| File | Action | What and why |
|---|---|---|
| `.changeset/react-native.md` | Create | Adds `@narada/react-native` and `@narada/ui-native` |

### Group 19: NitroUI SQLite module (first group of release 1c)

| File | Action | What and why |
|---|---|---|
| `packages/nitro/native/nitro.json`, `packages/nitro/native/src/specs/HybridDatabase.nitro.ts` | Create | Module declaration; the interface is below |
| `packages/nitro/native/cpp/HybridDatabase.{hpp,cpp}`, `cpp/sqlite3.c`, `cpp/vendor/*` | Create | C++ implementation over SQLite, shared by iOS and Android, including file hashing: the SQLite amalgamation plus vendored public-domain SHA-256 and MD5 C sources (`cpp/vendor/`). `randomUUID` uses `SecRandomCopyBytes` on iOS and `getrandom` in C++ on Android |
| `packages/nitro/native/ios/Paths.swift` | Create | Reads Application Support for `filesDir` on iOS |
| `packages/nitro/native/android/src/main/java/.../NaradaDatabaseInit.kt` | Create | Kotlin initializer that passes `context.filesDir` to the module at module load |
| `packages/nitro/native/Package.swift`, `android/CMakeLists.txt`, `android/build.gradle` | Create | iOS SwiftPM and Android builds, following `nitro-mmkv` |
| `packages/nitro/native/harness/store.harness.ts` | Create | `storeSuite` on the iOS simulator and Android emulator |

```ts
type SqlValue = string | number | null;
interface FileHashes { sha256: string; md5: string }
interface HybridDatabase extends HybridObject<{ ios: "c++"; android: "c++" }> {
  readonly filesDir: string;                       // app-private directory for the store and kept files
  open(path: string): void;
  close(): void;
  execute(sql: string, params: SqlValue[]): Promise<number>;  // rows changed
  query(sql: string, params: SqlValue[]): Promise<string>;    // rows as a JSON array of objects
  begin(): Promise<void>;
  commit(): Promise<void>;
  rollback(): Promise<void>;
  randomUUID(): string;
  hashFile(path: string): Promise<FileHashes>;
  copyFile(from: string, to: string): Promise<void>;
  removeFile(path: string): Promise<void>;
}
```

### Group 20: NitroUI adapter

| File | Action | What and why |
|---|---|---|
| `packages/nitro-networking/*` | Create | The `@narada/nitro-networking` fork of `nitro-networking` with nitro-ui pull requests #1253 (subprotocols) and #996 (close codes) applied, upstream's license and notices kept; `@narada/nitro` depends on it; retired when upstream merges both |
| `packages/nitro/src/{socket,store,app-state,index}.ts` | Create | Socket wrapper (protocols, real close codes, serialized sends), SQL store on the module (`begin`, `commit`, `rollback` behind one connection and one async queue), `upload` with fetch (progress jumps from 0 to 1), lifecycle with the socket closed in the background; the adapter checks `globalThis.btoa` (phoenix.js calls it for the subprotocol) and installs a small polyfill if missing; `backgroundSocketCloseMs: 30000` |
| `packages/nitro/src/sqlite-driver.ts` | Create | `SqlDriver` over the native module (`remove` uses `removeFile` under `filesDir`) |
| `packages/nitro/src/files.ts` | Create | `FileAccess` over `copyFile`, `removeFile` and `hashFile`, kept files under `filesDir/narada-outbox/` |
| `packages/nitro/harness/socket.harness.ts` | Create | `socketSuite` on device, run with `nitro-ui test --platform ios` or `--platform android` |

### Group 21: NitroUI example and release 0.3.0

| File | Action | What and why |
|---|---|---|
| `examples/nitro/*` | Create | Inbox and one room built with the `@narada/react` hooks, grouping and anchoring from the NitroUI support-chat app, "Load earlier" row |
| `examples/nitro/harness/scenarios.harness.ts` | Create | The nine checks in the NitroUI harness (restart: dispose and recreate the client in the same JS context, which is weaker than a reload) |
| `.github/workflows/nitro.yml` | Create | The NitroUI tier of Testing, "CI" (nightly): the same setup per platform as `native.yml`, running `nitro-ui test`: iOS on the macOS runner with Xcode 27 and the server from `tools/server/macos-native.sh`; Android on the Linux KVM runner with the same emulator setup and `adb reverse` |
| `.changeset/nitro.md` | Create | Adds `@narada/nitro` and `@narada/nitro-networking`; the native code ships inside `@narada/nitro` (`native/`), not as its own package |

Group 0 is the only server change. Client CI runs the server repository's Compose stack at the pinned server commit, so no other server code or contract change is needed.

### Verification Plan

*   **Continuous:** every pull request runs the tiers under Testing, "CI", plus `size-limit`, protocol drift, `check-hygiene`, gitleaks and the denylist check; the nightly job runs the rest; the weekly job compares the pinned contract files with the server's `main`.
*   **Release 1a is done when:** the nine checks pass in Node and in all three browsers against the minimum server commit and the pinned server commit; the extra scenarios pass; Goal 9's flows pass on the web demo; Goal 8's example is at most 30 lines of app code; the bundle budget holds.
*   **Release 1b is done when:** the nine checks, the extra scenarios and Goal 9's flows pass on an iOS simulator and an Android emulator, against the minimum and pinned server commits.
*   **Release 1c is done when:** the store conformance suite (`storeSuite`), the socket conformance suite (`socketSuite`) and the nine checks pass in the NitroUI harness on iOS and Android.
*   **By hand, before each release:** the maintainer runs the demo on a physical iPhone and an Android phone, turning airplane mode on and off during use (simulators don't cover radio changes).

--------------------------------------------------------------------------------

*Drafted with the Elephant-Goldfish Model (EGM)*
