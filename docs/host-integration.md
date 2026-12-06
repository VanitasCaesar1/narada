# Host integration

Narada does not sign users in. Your application does, and it tells Narada who the user is with
a JWT. This guide is for the backend that owns the users: what the token must contain, what
Narada does with it, and how your backend talks to Narada's admin API.

- Client apps use the client API, [`openapi.yaml`](openapi.yaml), with the user's JWT.
- Your backend uses the admin API, [`openapi-admin.yaml`](openapi-admin.yaml), with an admin
  key. Never put the key in a client app.

## The user token

Every client request sends `Authorization: Bearer <jwt>`. The deployment verifies it in one of
two modes, set with `NARADA_AUTH_MODE`.

| | `hs256` | `oidc` |
|---|---|---|
| Signature | HMAC-SHA256 with the shared secret `NARADA_HS256_SECRET` (at least 32 bytes) | The issuer's keys, found through OpenID Connect discovery at `NARADA_OIDC_ISSUER` |
| Algorithms | `HS256` only | `RS256` and `ES256` by default; `NARADA_OIDC_ALGORITHMS` changes the list |
| `iss` | Checked against `NARADA_HS256_ISSUER` when it is set | Always checked: it must be the configured issuer |
| `aud` | Checked against `NARADA_JWT_AUDIENCES` when it is set | Required: one of `NARADA_JWT_AUDIENCES` |

Claims:

- `sub` is required: a string of 1 to 255 bytes. It is the user's identity in Narada, called
  the *subject*, and it is the id your backend uses in the admin API. Use a stable, opaque id
  (a database id or UUID), never an email address or a name. A user is created the first time
  its subject is seen.
- `exp` is required and must lie in the future.
- `nbf` and `iat` are optional. When present, `nbf` must not lie in the future and `iat` must
  not lie more than 30 seconds in the future. All time checks (`exp`, `nbf`, `iat`) allow 30
  seconds of clock skew.
- `name` and `picture` are optional. `name` becomes the user's `display_name` (trimmed, cut to
  100 characters, ignored when empty). `picture` becomes the `avatar_url` and must be an
  `http` or `https` URL of at most 2048 bytes, or it is ignored. They update the stored profile
  only when they are valid and different from what is stored.

A token Narada cannot accept is `401 unauthorized`. A suspended user gets
`403 account_suspended`. If the deployment cannot verify tokens at all (an OIDC provider that
cannot be reached yet, or no auth configuration), the answer is `503 auth_unavailable`, which a
client retries with backoff.

**One issuer per deployment.** Narada stores a user as the pair (issuer, subject). In `hs256`
mode the issuer is the constant `narada:hs256`; in `oidc` mode it is the configured issuer.
Changing the mode or the issuer of a deployment that has data makes every existing user a new,
different user. Pick the mode before you have users.

**Expiry and the socket.** A token is checked when a request arrives and when a socket ticket is
issued. An open socket is not closed when its JWT expires. A new socket ticket needs a valid
JWT, so a client that reconnects must refresh its token first. Suspending a user and revoking
a device close their open sockets.

**Profiles in rooms.** A room member's `display_name` and `avatar_url` are copies, taken when the
user joins the room: the values the host gave for the member, otherwise the user's profile. A
later change of the profile in the JWT does not rewrite the memberships that already exist.
Update a member's copy with `PUT /admin/v1/rooms/{room_id}/members/{subject}`, which writes a
`membership.profile_updated` event. `GET /api/v1/users` always returns the current profile.

## What members can see

Every member object, `membership.*` event and `GET /api/v1/users` answer carries the user's
`subject`, and every room object carries its `external_key`. Any member of a room can read
both. Use opaque values for subjects and room keys, and never put personal data or a secret in
either.

## Rooms and members

Your backend decides who may talk to whom, and Narada stores the result.

1. `PUT /admin/v1/rooms/by-key/{external_key}` creates the room the first time and updates it
   after that. `external_key` is your own id for the room, so the call is safe to repeat. A
   `direct` room has exactly two members that never change. A `group` room needs an admin at
   all times.
2. `PUT /admin/v1/rooms/{room_id}/members/{subject}` adds a member, or changes a member's role,
   profile or `send_blocked` flag. `DELETE` removes the member and records an optional reason.
3. `POST /admin/v1/rooms/{room_id}/messages` posts a message from your backend: a `system` message
   (immutable, sent by the system user) or a `text` or `custom` message sent in the name of a
   member, which that member can edit and delete like any of their own.
4. `POST /admin/v1/users/{subject}/suspend` and `/unsuspend` block and unblock a user. A
   suspended user cannot call the client API, and open sockets are closed.

Users are addressed by subject in admin paths, percent-encoded (`auth0|abc` becomes
`auth0%7Cabc`). Rooms are addressed by `external_key` on the upsert and by the room id it
returns everywhere else.

Message posts carry a `client_message_id`, so a retry after a timeout does not post twice.
Upserts, member changes, removals and suspensions can be repeated with the same result.

## Admin keys

The admin API is off until you configure at least one key; see the README. A request without a
valid key is `401 unauthorized`. Keep the key in your backend's secret store and rotate it by
configuring two hashes, switching your backend, and removing the old one.

## Development tokens

For development and tests, `POST /admin/v1/tokens` mints a user token for any subject. It works
only in `hs256` mode with `NARADA_ADMIN_TOKEN_MINT=true` and is
`403 token_mint_disabled` otherwise. Do not use it as your sign-in.

## Versions

The `/api/v1` and `/admin/v1` contracts follow the policy in the README's *API stability*
section. Read `GET /api/v1/server` for the version and limits of a deployment, and
[`changelog.md`](changelog.md) for what changed at each feature level.
