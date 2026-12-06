# Threat model

This document lists what Narada protects, where trust changes hands, how a request or a byte gets in, and what can go wrong at each boundary. Every threat has the mitigation that exists in the code today, with the file that implements it, or it is marked **Open**. Open items become issues; none has a number yet.

It describes the server on `main` and is meant to be updated in the same pull request as a change that adds an entry point, a secret or a boundary. The companion [ASVS level 2 checklist](asvs-l2.md) works through the same code requirement by requirement. To report a vulnerability, follow [SECURITY.md](../../SECURITY.md).

Statuses used below:

- **Mitigated**: a control exists in the code and the file is named.
- **By design**: the behaviour is intended and recorded in a decision or in the design docs.
- **Open (issue to be filed)**: a gap. One line says what is missing.

## Scope and assumptions

In scope: the Narada server in `server/`, its HTTP API (`/api/v1`, `/admin/v1`), the realtime socket, the background jobs, and how it talks to Postgres and object storage.

Out of scope: the host application's own sign-in, the client SDKs and apps, and the operator's infrastructure (hosts, disks, backups, network). Where the operator carries a duty, the text says so.

Assumptions:

- The **host backend** is trusted. It signs users in, holds the admin key, and decides who may talk to whom.
- The **operator** is trusted. They set the environment variables, run the database and the object store, and run the reverse proxy.
- **Postgres** is trusted with every byte Narada stores. Anyone who can write to it can do anything Narada can.
- Clients, including their tokens, tickets and message content, are untrusted.

## Assets

| Asset | Where it lives | Why it matters |
|---|---|---|
| Messages, edits, reactions and the room ledger | Postgres | The product. Members must see only what their membership allows, and history must not be forged or silently reordered. |
| Room membership, roles and room settings | Postgres | They decide who can read and write. Changing them is the main route to unauthorized access. |
| Attachments | Object storage; metadata in Postgres | Files can be private. Access must follow room membership. |
| User identity: `subject`, `display_name`, `avatar_url`, status | Postgres | Co-members can read `subject` and `external_key`; they are meant to be opaque values (see [README](../../README.md#client-api)). |
| Device records and push tokens | Postgres (`devices`) | A push token lets someone send notifications to a device. Tokens are stored as plain text and cleared when a device is revoked. |
| User access tokens (JWTs from the host) | In transit only; Narada keeps no copy | A stolen token acts as that user until it expires. |
| Socket tickets | In transit only; signed, valid for 60 seconds | A stolen ticket opens a socket for one user and device. |
| Admin API keys | Only SHA-256 hashes in `NARADA_ADMIN_API_KEYS`; the key itself in the host's secret store | A key can change any room and member, post as any member, suspend users and (when enabled) mint tokens for any subject. |
| `NARADA_HS256_SECRET` (hs256 mode) | Environment | Anyone holding it can sign a token for any subject. |
| `SECRET_KEY_BASE` | Environment | Signs socket tickets and the sync and search cursors. |
| Object storage credentials | Environment | Full access to every attachment in the bucket. |
| Database URL and password | Environment | Full access to everything above. |
| Future: push provider credentials, LiveKit API key and secret | Environment | Not implemented. See Future boundaries. |

## Trust boundaries

```
 app (untrusted) ──HTTPS / WSS──► reverse proxy ──► Narada ──► Postgres
                                                      │  └───► Oban jobs (stored in Postgres)
 app ──presigned PUT / GET──► object storage ◄────────┤
 host backend (trusted) ──HTTPS, admin key──► Narada  ├───► OIDC issuer (oidc mode)
                                                      ├- - -► push providers (future)
                                                      └- - -► LiveKit (future)
```

| # | Boundary | Trust change |
|---|---|---|
| B1 | App to Narada (`/api/v1`, the socket) | Untrusted client to the server. Every request is authenticated and authorized by Narada. |
| B2 | Host backend to Narada (`/admin/v1`) | Trusted backend to the server, over an admin key. |
| B3 | Narada to Postgres | Server to its store. |
| B4 | Narada and the app to object storage | Narada signs short-lived URLs; the app then talks to the store directly, so uploaded bytes never pass through Narada. |
| B5 | Narada to the OIDC issuer (oidc mode only) | Narada fetches discovery data and signing keys from a third party it is configured to trust. |
| B6 | Narada node to Narada node (optional cluster) | Erlang distribution between nodes. |
| B7 | Reverse proxy to Narada | The proxy terminates TLS and sees client addresses. Narada does not. |
| B8 | Narada to push providers | Future, stage 2a. |
| B9 | Narada and apps to LiveKit | Future, stage 4. |

## Entry points

| Entry point | Authentication | Code |
|---|---|---|
| `GET /health` | None | `server/lib/narada_web/router.ex` |
| `/api/v1/*` (HTTP, 27 routes) | User JWT in `Authorization: Bearer` | `NaradaWeb.AuthPlug`, `server/lib/narada_web/plugs/auth_plug.ex` |
| `/admin/v1/*` (7 routes) | Admin key in `Authorization: Bearer` | `NaradaWeb.Plugs.AdminAuth`, `server/lib/narada_web/plugs/admin_auth.ex` |
| `/socket` (WebSocket; topics `room:*`, `inbox:*`, `presence:*`) | Socket ticket in the `Sec-WebSocket-Protocol` header | `server/lib/narada_web/channels/user_socket.ex`, `server/lib/narada/socket_ticket.ex` |
| Presigned PUT and GET URLs on the object store | The signature in the URL | `server/lib/narada/storage/s3.ex`, `server/lib/narada/attachments.ex` |
| Oban jobs: ledger dispatch, message notifications, attachment cleanup and deletion, storage object deletion, sync pruning | Not reachable from outside. Jobs are inserted by Narada code and stored in Postgres | `server/config/config.exs`, the `*_worker.ex` files |
| `/dev/dashboard` (LiveDashboard) | None. Compiled in only when `dev_routes` is set, which only `server/config/dev.exs` does | `server/lib/narada_web/router.ex` |

## Threats by boundary

### B1: App to Narada

| | Threat | Mitigation today | Status |
|---|---|---|---|
| S | A forged or tampered user token | Signature checked; `sub` (1 to 255 bytes) and `exp` required; `iss`, `aud`, `nbf` and `iat` checked as configured; 30 s of leeway (`server/lib/narada/auth.ex`). hs256 accepts `HS256` only; oidc accepts an asymmetric allow-list and never `none` or `HS*` (`server/lib/narada/config.ex`). | Mitigated |
| S | A weak HS256 secret | Boot raises if the secret is under 32 bytes (`server/lib/narada/config.ex`). Entropy is not checked. | Mitigated |
| S | Two issuers with the same `sub` become one user | Users are keyed by (issuer, subject); the issuer comes from deployment config, never from the token (`server/lib/narada/accounts.ex`). | Mitigated |
| S | A stolen user token is used until it expires | A suspended user is refused (`403 account_suspended`) and their sockets are closed. Nothing else revokes a token before `exp`; the host chooses the lifetime (`docs/host-integration.md`). | Open (issue to be filed): no server-side token revocation or denylist |
| S | A socket ticket is stolen and replayed | Signed with `SECRET_KEY_BASE`, valid 60 s, bound to one user and device, sent in the subprotocol header and never in the URL, issued with `Cache-Control: no-store`. Connect re-checks that the user is not suspended and the device is active (`server/lib/narada/socket_ticket.ex`, `server/lib/narada_web/channels/user_socket.ex`). | Open (issue to be filed): a ticket is not single-use, so it can be replayed within its 60 seconds |
| S | A cross-site page opens a socket as the user | The ticket is required and is not a cookie. The socket's `check_origin` is built from `PHX_HOST`, `NARADA_ALLOWED_ORIGINS` and `NARADA_CHECK_ORIGIN` (`server/config/runtime.exs`). | Mitigated |
| T | Malformed or oversized input | JSON only (`415` for other types), bodies at most 1 MB, socket frames at most 256 KiB, at most 100 channels per socket (`server/lib/narada_web/endpoint.ex`, `server/lib/narada/limits.ex`). Strict typed parsers refuse coercion and `null` (`server/lib/narada_web/params.ex`, `message_params.ex`). | Mitigated |
| T | A cursor edited or taken from another user | Sync and search cursors are signed and expire (`server/lib/narada/sync.ex`, `server/lib/narada/chat.ex`). | Mitigated |
| T | A retried or replayed write is applied twice | Writes carry a client-chosen operation id; the ledger stores a fingerprint and replays the result or answers `operation_conflict` (`server/lib/narada/ledger.ex`). | Mitigated |
| R | A user or a failed attempt cannot be traced | Messages and ledger events carry the sender or actor id; every request has a `request_id` in the log (`server/config/config.exs`). Failed authentication and access-control denials appear only as an HTTP status in the request log, with no event of their own and no user id. | Open (issue to be filed): no security audit log |
| I | A non-member learns that a room exists | A non-member gets `room_not_found`, the same as for a missing room (`server/lib/narada_web/controllers/error_codes.ex`). | Mitigated |
| I | One user reads another's rooms, messages, presence or profile | Every read checks active membership; presence is visible only through shared active membership; `GET /users` returns only users who share or shared a room; attachments are checked against the sequence at which they were attached (`server/lib/narada/chat.ex`, `server/lib/narada/ledger.ex`, `server/lib/narada/attachments.ex`). | Mitigated |
| I | Co-members read each other's `subject` and `external_key` | Documented. The host must use opaque values (README, "Client API"). | By design |
| I | Search terms leak through the URL | `GET /rooms/{room_id}/search` takes the term as the query parameter `q`, so a proxy access log can record it. | Open (issue to be filed): move the term out of the query string (for example a POST) |
| I | Error messages or headers disclose internals | Error messages are fixed catalog strings; no `Server` header is set; `server_version` is returned only to authenticated users (`server/lib/narada_web/controllers/error_json.ex`). | Mitigated |
| D | A user floods writes | Per-user, per-minute limits on `send`, `reaction`, `upload` and `typing`, shared by HTTP and the socket, counted per node (`server/lib/narada/rate_limit.ex`). | Mitigated for those four actions |
| D | A user floods every other route | Reads, sync, receipts, presence, socket tickets, device and member calls have no limit today. Group 7 of the client platform design plans limits on every client route. | Open (issue to be filed) |
| D | An attacker guesses tokens or floods failed authentication | Narada does not count failures. The reverse proxy limits failed authentication per IP (decision D2). | By design |
| D | One socket takes too many resources | Frame size, channels per socket and typing rate are capped (`server/lib/narada/limits.ex`). | Mitigated |
| E | A member acts beyond their role | One authorization point, `Narada.Policy.authorize/4`, checks membership, room freeze, send blocks, the action's permission and edit and delete windows (`server/lib/narada/policy.ex`). Direct-room membership is fixed. | Mitigated |
| E | A user uses someone else's upload or message | An upload session is bound to its user and room; an attachment can only be added to the caller's own message in that room (`server/lib/narada/attachments.ex`). | Mitigated |
| E | A suspended user or revoked device keeps access | Suspension returns `403` on every route and closes sockets; revoking a device closes its socket and blocks new tickets (`server/lib/narada/devices.ex`, `user_socket.ex`). | Mitigated |
| E | A socket outlives its token | An open socket is not closed when the JWT expires (`docs/host-integration.md`). | Open (issue to be filed): close or re-authenticate a socket at token expiry |

### B2: Host backend to Narada

| | Threat | Mitigation today | Status |
|---|---|---|---|
| S | An admin key is guessed or stolen | Keys are 256-bit random values created by the operator. Narada keeps only the SHA-256 hash and compares it in constant time with no early exit. Admin routes get no CORS headers, so a browser cannot call them cross-origin (`server/lib/narada_web/plugs/admin_auth.ex`, `plugs/cors.ex`). The key belongs in the host's secret store, never in an app (`docs/host-integration.md`). | Mitigated; a leaked key is full admin power |
| S | The admin API is open by mistake | It is off until a key is configured: every request gets `401` and boot logs a warning. A malformed key list fails boot (`server/lib/narada/config.ex`). | Mitigated |
| S | A key must be rotated | Several keys can be configured at once, each with an id, so a new key can be added before the old one is removed. | Mitigated |
| T | Token minting is abused | `POST /admin/v1/tokens` is off unless `NARADA_ADMIN_TOKEN_MINT=true`, works in hs256 mode only (boot raises in oidc mode), and bounds the lifetime to 60 s to 24 h (`server/lib/narada_web/controllers/admin/token_controller.ex`). A key holder can still mint a token for any subject. | By design |
| R | Admin actions cannot be attributed | The key id is added to the log metadata of each request (`admin_auth.ex`). Writes made through the admin API are stored like any other write; the key id is not stored with them. | Open (issue to be filed): no durable record of which key made a change |
| D | The admin API is flooded | `/admin/v1` is exempt from rate limits (decision D1). Access to it is limited by the admin key and by network controls. | By design |
| E | An admin key can do everything | Intended: the host backend is trusted. Keys have no scopes. | By design |

### B3: Narada to Postgres

| | Threat | Mitigation today | Status |
|---|---|---|---|
| T | SQL injection | Queries use Ecto with bound parameters. The few `fragment/1` calls take bound values, not interpolated strings (`server/lib/narada/chat.ex`, `server/lib/narada/ledger/verify.ex`). | Mitigated |
| T | Concurrent requests corrupt ordering or limits | Writes lock the room row and take the next ledger sequence in one transaction (`server/lib/narada/attachments.ex`, `server/lib/narada/ledger.ex`). | Mitigated |
| I | The database connection is read on the wire | TLS to Postgres is not set up by Narada; `ssl: true` is commented out in `server/config/runtime.exs`. | Open (issue to be filed): support and document TLS to Postgres |
| I | Data is read from disk or a backup | Narada does not encrypt stored data. Message bodies and push tokens are plain text in Postgres. Disk and backup encryption is the operator's duty and is not yet documented. | Open (issue to be filed) |
| I | The database password leaks | It is read from `DATABASE_URL` at boot. The Compose file's literals are development values (README, "Quickstart"). | Mitigated |
| D | Old data grows without bound | Sync entries are pruned daily (`server/lib/narada/sync/prune_worker.ex`); expired attachments are removed (`server/lib/narada/attachments/cleanup_worker.ex`). Messages are kept until a host removes the room. | Open (issue to be filed): no message retention setting |

### B4: Object storage and presigned URLs

| | Threat | Mitigation today | Status |
|---|---|---|---|
| T | A client uploads a different file than it declared | A presigned PUT signs `content-type`, `content-length` and `content-md5`. Completion then reads the object's size and type from the store and abandons the upload if they differ (`server/lib/narada/storage/s3.ex`, `server/lib/narada/attachments.ex`). | Mitigated |
| T | A client chooses where its object goes | The key is `<prefix>attachments/<room_id>/<session_id>`, generated by the server; no client text is in it (`server/lib/narada/media.ex`). | Mitigated |
| T | An uploaded file is not what its type says, or is malicious | Content is not inspected and not scanned. Only the declared type is checked against the allowed list. | Open (issue to be filed): no content sniffing or malware scan |
| I | A non-member downloads an attachment | The download route checks membership at the sequence where the attachment was attached, then returns a presigned GET URL valid 300 s (`server/lib/narada/attachments.ex`). A copied URL works until it expires. | Mitigated |
| I | The bucket is publicly readable | Narada relies on presigned URLs and never makes objects public. The bucket must be private; that is the operator's duty. | Open (issue to be filed): state it in the Deployment docs |
| T | Stored active content runs in a browser | Inline display only for JPEG, PNG, WebP, GIF, HEIC, HEIF, video and audio; everything else, SVG included, is served as an attachment with the declared type (`server/lib/narada/storage.ex`). `NARADA_UPLOAD_ALLOWED_TYPES=*` widens what can be stored. | Mitigated; the wildcard is By design |
| D | Storage is filled | Size cap (default 25 MiB), allowed types, at most 10 files per request, upload rate limit, and a job that removes abandoned sessions (`server/lib/narada/limits.ex`, `server/lib/narada/attachments/cleanup_worker.ex`). No per-user quota. | Open (issue to be filed): per-user storage quota |
| I | Storage credentials or traffic leak | Credentials come from the environment. Requests to an `https` endpoint verify the certificate; an `http` endpoint is allowed (`server/lib/narada/storage/s3.ex`). | Mitigated for https endpoints |

### B5: OIDC issuer (oidc mode)

| | Threat | Mitigation today | Status |
|---|---|---|---|
| S | Narada accepts a token from the wrong issuer or for the wrong service | `iss` is always checked against `NARADA_OIDC_ISSUER`; `aud` must contain one of `NARADA_JWT_AUDIENCES` (`server/lib/narada/auth.ex`). | Mitigated |
| D | An unknown key id forces repeated key fetches | At most one fetch for unknown key ids per 30 s; when the issuer cannot be reached, the answer is `503 auth_unavailable`, never an accepted token (`server/lib/narada/auth.ex`). | Mitigated |

### B6: Node to node

| | Threat | Mitigation today | Status |
|---|---|---|---|
| S, E | A stranger joins the Erlang cluster and runs code | Clustering is off by default (`NARADA_CLUSTER_STRATEGY=none`). When on, nodes trust the release cookie, which a published image shares between deployments (`server/config/runtime.exs`). | Open (issue to be filed): require an operator-set release cookie before clustering, and document that distribution ports must not be public |

### B7: Reverse proxy

| | Threat | Mitigation today | Status |
|---|---|---|---|
| I | Traffic travels in clear text | Narada redirects plain HTTP to HTTPS and sends HSTS, reading the scheme from `X-Forwarded-Proto`; `/health` is exempt (`server/lib/narada_web/plugs/force_ssl.ex`). TLS itself ends at the proxy. | Mitigated when a proxy terminates TLS |
| D | Failed-authentication floods and per-IP abuse | The proxy enforces per-IP limits on failed authentication (decision D2). Narada never sees client addresses. | By design |
| S | A client forges `X-Forwarded-Proto` | Only decides whether to redirect. No authentication or authorization reads a proxy header. | Mitigated |

### Future boundaries

These are not implemented. Each gets its own rows here when it is built.

- **Push providers (B8, stage 2a).** Narada will hold provider credentials and send notifications through an adapter. Today the only adapter is `Narada.Push.Noop`, which does nothing, and a notification is built with the title "New message" and an empty body (`server/lib/narada/push.ex`). Device push tokens are stored today and cleared when a device is revoked. To assess: where credentials live, token handling and rotation, and keeping message content out of notifications.
- **LiveKit (B9, stage 4).** Narada will mint call tokens from a LiveKit API key and secret and may receive webhooks. To assess: scoping each token to room membership, token lifetime, webhook signature checks, and where the secret lives.

## Decisions

**D1. `/admin/v1` is exempt from the planned rate limits.** The host backend holds the admin key and is trusted. Bulk host jobs and the test harness need the route's full speed. The admin key and network controls limit who can reach it. A leaked key is a credential problem and is handled by rotation, not by a rate limit.

**D2. The reverse proxy enforces per-IP limits on failed authentication.** Narada does not see client addresses, and a limit it counted per user could not apply to a request that has no valid user. The proxy sees the address, so it counts failed requests (`401` and `403`) per IP and blocks floods. The README's "Deployment" section states this as a requirement for operators.

**Rate limits today and planned.** Narada's own rate limits cover only `send`, `reaction`, `upload` and `typing`, per user and per minute, counted per node (so a cluster of N nodes allows N times the setting). Limits on every client route are planned in Group 7 of the client platform design: the classes `read`, `write`, `sync`, `socket_ticket`, `receipt` and `presence`, sized so that normal recovery traffic never hits `rate_limited`. Until they ship, the unlimited routes listed under B1 rely on the proxy and on the host's own controls.

## Open items

Each of these becomes an issue. They are repeated here in one place.

1. No server-side revocation of a user token before `exp`.
2. A socket ticket can be replayed within its 60 seconds.
3. An open socket is not closed when its token expires.
4. No security audit log of failed authentication and access-control denials.
5. Search terms travel in the URL query string.
6. Rate limits cover only four actions (planned: Group 7).
7. No durable record of which admin key made a change.
8. TLS to Postgres is not supported or documented.
9. No encryption of stored data by Narada, and no operator guidance on it.
10. No message retention setting.
11. Uploaded content is neither inspected nor scanned.
12. The bucket-must-be-private rule is not documented.
13. No per-user storage quota.
14. Clustering relies on a release cookie shared by published images.
