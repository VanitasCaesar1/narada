<img src="assets/icon.svg" width="64" height="64" alt="">

# Narada

An open-source messaging server in Elixir and Phoenix. Your application owns its users and decides who may talk to whom; Narada stores the rooms, members and messages, keeps every client in sync over WebSockets, and exposes a small admin API for your backend.

**Status: pre-0.1. APIs may change.** From v0.1.0, `/api/v1` and `/admin/v1` follow the policy in [API stability](#api-stability).

## Quickstart

You need Docker with Compose.

```sh
cd server
docker compose up -d --build narada
curl -fsS --retry 30 --retry-delay 2 --retry-all-errors http://localhost:4000/health
```

The first start runs the database migrations before the server listens, so the `curl` retries until it answers. This starts the server on port 4000 with Postgres 17 and an S3-compatible object store for attachments. Every credential in `server/compose.yaml` is a development literal. Never reuse them in a real deployment.

The baseline migrations are edited in place until the first release. After pulling a change that touches one, recreate the development database: `mix ecto.reset` in `server/`, or `docker compose down -v` for the Compose stack.

To run the end-to-end smoke test against the same stack:

```sh
docker compose -f compose.yaml -f compose.smoke.yaml run --rm smoke
```

### Admin keys

The admin API is off until you configure at least one key. Create a key and its hash:

```sh
KEY=$(openssl rand -hex 32)
printf %s "$KEY" | shasum -a 256 | cut -d' ' -f1
```

On Linux, `sha256sum` prints a trailing ` -` after the hash; strip it (for example with `cut -d' ' -f1`). Put the hash in `NARADA_ADMIN_API_KEYS` as `<id>:<hash>` (several keys are comma-separated) and keep the key itself in your backend's secret store. Your backend sends it as `Authorization: Bearer <key>`.

## Configuration

All configuration is by environment variable, read in `server/config/runtime.exs`.

| Variable | Required | Default | Notes |
|---|---|---|---|
| `DATABASE_URL`, `SECRET_KEY_BASE` | yes | none | |
| `PHX_HOST` | yes | none | Boot raises if it is unset |
| `NARADA_PUBLIC_URL` | no | `https://$PHX_HOST`; `http://$PHX_HOST` when `NARADA_FORCE_SSL=false` | Endpoint URL and the ticket's `socket_url` |
| `PORT` | no | `4000` | |
| `POOL_SIZE` | no | `10` | |
| `ECTO_IPV6` | no | off | `true` or `1` turns it on |
| `PHX_SERVER` | no | off | Any value starts the server (releases set it) |
| `NARADA_FORCE_SSL` | no | `true` | Compose sets `false`; `/health` is excluded |
| `NARADA_ALLOWED_ORIGINS` | no | empty | Comma-separated origins for CORS. `*` allows any origin for CORS only; it is not a wildcard for sockets |
| `NARADA_CHECK_ORIGIN` | no | `NARADA_ALLOWED_ORIGINS` plus `https://$PHX_HOST` and `//$PHX_HOST` | Comma-separated WebSocket origins; the `PHX_HOST` origins are always added. `false` turns the check off |
| `NARADA_CLUSTER_STRATEGY` | no | `none` | `gossip` or `dns`. `dns` is libcluster's DNSPoll and reads `NARADA_CLUSTER_DNS_QUERY` |
| `NARADA_CLUSTER_DNS_QUERY` | with `dns` | none | The DNS name that DNSPoll queries |
| `NARADA_AUTH_MODE` | yes | none | `hs256` or `oidc` |
| `NARADA_HS256_SECRET` | for hs256 | none | At least 32 bytes |
| `NARADA_HS256_ISSUER` | no | none | Turns on `iss` checking. It does not change `users.issuer` |
| `NARADA_JWT_AUDIENCES` | for oidc | none | Comma-separated. Optional for hs256 |
| `NARADA_OIDC_ISSUER` | for oidc | none | |
| `NARADA_OIDC_ALGORITHMS` | no | `RS256,ES256` | |
| `NARADA_ADMIN_API_KEYS` | no | empty | Admin API off: every admin request gets 401. Boot logs a warning when unset; a malformed value raises at boot |
| `NARADA_ADMIN_TOKEN_MINT` | no | `false` | Boot raises if it is true in oidc mode |
| `NARADA_S3_BUCKET` | no | none | Setting it turns storage on |
| `NARADA_S3_ENDPOINT`, `NARADA_S3_REGION`, `NARADA_S3_ACCESS_KEY_ID`, `NARADA_S3_SECRET_ACCESS_KEY` | with the bucket | none | Boot raises if any is missing |
| `NARADA_S3_PUBLIC_ENDPOINT` | no | the endpoint | |
| `NARADA_S3_FORCE_PATH_STYLE` | no | `false` | |
| `NARADA_STORAGE_PREFIX` | no | empty | |
| `NARADA_ATTACHMENT_RETENTION_DAYS` | no | permanent | A positive integer; anything else raises at boot |
| `NARADA_UPLOAD_MAX_BYTES` | no | `26214400` | Upload size cap: an integer from 1 to 5368709120 (the single presigned PUT limit). Anything else raises at boot |
| `NARADA_UPLOAD_ALLOWED_TYPES` | no | images, video, audio, PDF, text, zip and Office types | `*` alone allows any well-formed type, or a comma-separated list of `type/subtype` (no wildcards or parameters). Downloads are inline only for JPEG, PNG, WebP, GIF, HEIC, HEIF, video and audio; everything else, SVG included, is an attachment. Anything invalid raises at boot |
| `NARADA_RATE_LIMIT_SEND`, `_REACTION`, `_UPLOAD`, `_TYPING`, `_READ`, `_WRITE`, `_SYNC`, `_SOCKET_TICKET`, `_RECEIPT`, `_PRESENCE` | no | `40`, `60`, `20`, `60`, `600`, `120`, `120`, `30`, `600`, `60` | Requests per user per minute for each class of route and socket event (the admin API is not limited), an integer from 0 to 10000; `0` turns that limit off. Counted per node, so in a cluster the effective limit is the number of nodes times the setting. Anything else raises at boot |
| `NARADA_BENCH_METRICS` | no | `false` | `true` logs one JSON line tagged `bench_metrics` every 10 seconds with count, median, p95 and p99 for the send transaction time and the insert-to-broadcast time. For load runs; anything but `true` or `false` raises at boot |
| `config :narada, :push_adapter` | no | `Narada.Push.Noop` | A config key, not an env var. The default does nothing |

## Deployment

Run Narada behind a reverse proxy. The proxy should terminate TLS and enforce per-IP rate limits on failed authentication (`401` and `403` responses): behind the proxy Narada sees the proxy's address rather than the client's, and its own rate limits count only authenticated users. Narada redirects plain HTTP to HTTPS using `X-Forwarded-Proto` unless `NARADA_FORCE_SSL=false`. Keep the object store bucket private; Narada gives clients short-lived presigned URLs and never makes objects public. The [threat model](docs/security/threat-model.md) lists what Narada protects and which controls are left to the operator.

## Client API

Apps talk to Narada over HTTP under `/api/v1` and over one WebSocket. Both use the user's JWT from your application. Start with the [client quickstart](docs/client-quickstart.md), which walks through tokens, devices, messages and the socket with `curl`.

| Document | What it covers |
|---|---|
| [`docs/client-quickstart.md`](docs/client-quickstart.md) | Get a token, register a device, send and read messages, open the socket |
| [`docs/openapi.yaml`](docs/openapi.yaml) | Every `/api/v1` operation and every wire shape, including the realtime event payloads (OpenAPI 3.1) |
| [`docs/protocol/realtime.md`](docs/protocol/realtime.md) | The socket: connecting, topics, events, ordering, recovery |
| [`docs/protocol/errors.md`](docs/protocol/errors.md) | The error object and the catalog of error codes, with what a client does for each |
| [`docs/host-integration.md`](docs/host-integration.md) | For your backend: the user JWT, rooms and members, admin keys |
| [`docs/openapi-admin.yaml`](docs/openapi-admin.yaml) | Every `/admin/v1` operation (OpenAPI 3.1) |
| [`docs/changelog.md`](docs/changelog.md) | What changed at each feature level |

`GET /api/v1/server` reports the contract version (`api_version`, `feature_level`), what the deployment has switched on (`features`, for example whether file storage is configured) and every limit of the deployment: upload size and types, message sizes, page sizes, socket frame and channel caps, and the rate limits. Clients read limits from it and never hardcode them.

A room object carries its `external_key`, and every member object carries the user's `subject`. Every member of a room can read both, so use opaque values for them and never put personal data or a secret in either.

## Admin API

The admin API lives under `/admin/v1`. [`docs/openapi-admin.yaml`](docs/openapi-admin.yaml) describes every operation, and [`docs/host-integration.md`](docs/host-integration.md) explains how your backend uses it. Every request sends `Authorization: Bearer <key>` (see Admin keys). Users are addressed by JWT subject, percent-encoded in paths (`auth0|abc` becomes `auth0%7Cabc`). Rooms are addressed by `external_key` on the upsert and by the room id it returns everywhere else. Errors use one envelope with a stable `code`. A message the admin API posts under a member's id belongs to that member, who can edit and delete it like one they sent; only `system` messages are immutable.

| Method and path | Success | Errors |
|---|---|---|
| `PUT /admin/v1/rooms/by-key/:external_key` | 201 on create, 200 if the room exists; `{data: room_admin}` | 409 `kind_mismatch`, `direct_members_fixed`, `member_limit`, `last_admin`; 422 `validation_failed` |
| `PUT /admin/v1/rooms/:room_id/members/:subject` | 201 if added, 200 if updated; `{data: member}` | 404 `room_not_found`; 409 `direct_members_fixed`, `member_limit`, `last_admin`; 422 `validation_failed` |
| `DELETE /admin/v1/rooms/:room_id/members/:subject` | 204, also when the user exists but is not a member. A removal writes one `membership.left` room event with `cause: "removed_by_host"` and the optional `reason` | 404 `room_not_found`, `user_not_found`; 409 `direct_members_fixed`, `last_admin` |
| `POST /admin/v1/rooms/:room_id/messages` | 201 `{data: message}`; 200 for an idempotent replay | 404 `room_not_found`; 409 `user_suspended`; 422 `operation_conflict`, `sender_required`, `sender_not_member`, `validation_failed` |
| `POST /admin/v1/users/:subject/suspend` and `/unsuspend` | 200 `{data: {user_id, subject, status}}` | 404 `user_not_found` (unsuspend only) |
| `POST /admin/v1/tokens` | 201 `{data: {token, token_type: "Bearer", expires_at, user_id, subject}}` | 403 `token_mint_disabled` (oidc mode or the flag off); 422 `validation_failed` |

## API stability

From v0.1.0 the `/api/v1` client API, the realtime protocol (version 1) and the `/admin/v1` admin API are stable. Their stability does not depend on the server's own version number. A change to either contract is recorded in [`docs/changelog.md`](docs/changelog.md) under a *feature level* that `GET /api/v1/server` reports.

**Allowed inside v1 (additive):** new routes, new optional request fields, new response fields, new event types, new values of open enums, new error codes (only for a condition that could not occur before, or that used to return `internal`), and new keys in `details`, in the error object or in a channel reply. Clients must ignore unknown fields, event names, `details` keys and codes.

**Breaking, so it waits for `/api/v2` (or `/admin/v2`, or protocol version 2):** removing or renaming a route, field, event, error code or channel input; changing a status code or the type of a field; making an optional request field required; changing whether a field can be `null`; changing an enum between open and closed; renaming an `operationId` or a component schema; making an unpaged list paged; lowering a protocol ceiling; and changing a stored event payload other than by adding to it. A protocol version 2 would be served on a new socket path; `/socket` stays protocol 1.

**Wire rules.**

- Keys are `snake_case`. A field name has one type and one meaning within each object type.
- Ids are lowercase UUID strings and are opaque: no version checks, no time derived from them, no ordering by them.
- Integers are at most 2^53-1. Order comes from `sequence` (or `version` for rooms), never from timestamps.
- Timestamps are RFC 3339 UTC with six fractional digits and a trailing `Z`.
- Responses, replies and events always carry every documented field; "no value" is `null`. Requests treat a missing field as the default and a `null` as `invalid_request`.
- Every response enum is open, so handle an unknown value: an unknown `room.event` type advances the cursor, an unknown `inbox.updated` reason means "replace the row", an unknown `message.type` renders as unsupported (using `body` if present), and an unknown error `code` is handled by its `status`. Every request enum is closed.

**Limits.** The protocol ceilings are fixed in code and frozen: socket frame size, channels per socket, request body size, message body and `custom` size, and the page-size maximums. Deployment limits (upload size and types, room members, presence query size, rate limits) are whatever `GET /api/v1/server` reports; an operator changing one is not a contract change.

**Stable and diagnostic.** `error.code`, `status`, each code's client action and the keys of `details` are stable. `error.message`, `details.reason` and `fields[].message` are for people and logs; do not branch on them.

**Deprecation.** A deprecated route, field, event or code is marked `deprecated: true` in the OpenAPI file and recorded in the changelog. It stays until the next major version. `Deprecation` and `Sunset` headers will be added with the first real deprecation.

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).

## License

Narada is licensed under the GNU Affero General Public License, version 3 only (`AGPL-3.0-only`). See [LICENSE](LICENSE).

If you run a modified version of Narada as a network service, the AGPL requires you to offer its source code to the people who use that service.
