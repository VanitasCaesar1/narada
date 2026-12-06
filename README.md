<img src="assets/icon.svg" width="64" height="64" alt="">

# Narada

An open-source messaging server in Elixir and Phoenix. Your application owns its users and decides who may talk to whom; Narada stores the rooms, members and messages, keeps every client in sync over WebSockets, and exposes a small admin API for your backend.

**Status: pre-0.1. APIs may change.**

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
| `NARADA_RATE_LIMIT_SEND`, `_REACTION`, `_UPLOAD`, `_TYPING` | no | `40`, `60`, `20`, `60` | Requests per user per minute, an integer from 0 to 10000; `0` turns that limit off. Counted per node, so in a cluster the effective limit is the number of nodes times the setting. Anything else raises at boot |
| `config :narada, :push_adapter` | no | `Narada.Push.Noop` | A config key, not an env var. The default does nothing |

## Admin API

The admin API lives under `/admin/v1`. Every request sends `Authorization: Bearer <key>` (see Admin keys). Users are addressed by JWT subject, percent-encoded in paths (`auth0|abc` becomes `auth0%7Cabc`). Rooms are addressed by `external_key` on the upsert and by the room id it returns everywhere else. Errors use one envelope with a stable `code`. A message the admin API posts under a member's id belongs to that member, who can edit and delete it like one they sent; only `system` messages are immutable.

| Method and path | Success | Errors |
|---|---|---|
| `PUT /admin/v1/rooms/by-key/:external_key` | 201 on create, 200 if the room exists; `{data: room_admin}` | 409 `kind_mismatch`, `direct_members_fixed`, `member_limit`, `last_admin`; 422 `validation_failed` |
| `PUT /admin/v1/rooms/:room_id/members/:subject` | 201 if added, 200 if updated; `{data: member}` | 404 `room_not_found`; 409 `direct_members_fixed`, `member_limit`, `last_admin`; 422 `validation_failed` |
| `DELETE /admin/v1/rooms/:room_id/members/:subject` | 204, also when the user exists but is not a member. A removal writes one `membership.left` room event with `cause: "removed_by_host"` and the optional `reason` | 404 `room_not_found`, `user_not_found`; 409 `direct_members_fixed`, `last_admin` |
| `POST /admin/v1/rooms/:room_id/messages` | 201 `{data: message}`; 200 for an idempotent replay | 404 `room_not_found`; 409 `user_suspended`; 422 `operation_conflict`, `sender_required`, `sender_not_member`, `validation_failed` |
| `POST /admin/v1/users/:subject/suspend` and `/unsuspend` | 200 `{data: {user_id, subject, status}}` | 404 `user_not_found` (unsuspend only) |
| `POST /admin/v1/tokens` | 201 `{data: {token, token_type: "Bearer", expires_at, user_id, subject}}` | 403 `token_mint_disabled` (oidc mode or the flag off); 422 `validation_failed` |

## Contributing and security

See [CONTRIBUTING.md](CONTRIBUTING.md) and [SECURITY.md](SECURITY.md).

## License

Narada is licensed under the GNU Affero General Public License, version 3 only (`AGPL-3.0-only`). See [LICENSE](LICENSE).

If you run a modified version of Narada as a network service, the AGPL requires you to offer its source code to the people who use that service.
