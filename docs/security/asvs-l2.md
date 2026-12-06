# OWASP ASVS 4.0.3 level 2 checklist

This is Narada's self-assessment against every requirement of the [OWASP Application Security Verification Standard](https://owasp.org/www-project-application-security-verification-standard/) 4.0.3 that applies at level 2 (chapters V1 to V14). Level 1 requirements are included, because level 2 contains them. Each requirement is paraphrased in short form; the standard's own text is the authority.

It was written against the code on `main`. Where a status says **Met**, the file that does the work is named. When a claim could not be confirmed in the code, the requirement is marked **Open** rather than Met. The [threat model](threat-model.md) explains the boundaries these requirements are applied to. To report a vulnerability, follow [SECURITY.md](../../SECURITY.md).

## Statuses

| Status | Meaning |
|---|---|
| Met | The code, configuration or CI does this today. The note says where. |
| Not applicable | The requirement concerns something Narada does not have, with the reason. Narada is an API server with no server-rendered HTML, no password storage (sign-in is delegated to the host's JWT or OIDC provider), no cookies on the API, and no native code. |
| Fixed by a merged pull request | The gap was closed by a pull request, which is linked. No pull request exists yet, so this status is unused for now. |
| Open | A gap, with one line on what is missing. An issue is to be filed for each; none has a number yet. |

## Summary

| Chapter | Requirements | Met | Not applicable | Fixed by a merged pull request | Open |
|---|---:|---:|---:|---:|---:|
| V1 Architecture, Design and Threat Modeling | 38 | 21 | 2 | 0 | 15 |
| V2 Authentication | 53 | 4 | 47 | 0 | 2 |
| V3 Session Management | 18 | 4 | 11 | 0 | 3 |
| V4 Access Control | 9 | 7 | 2 | 0 | 0 |
| V5 Validation, Sanitization and Encoding | 30 | 17 | 13 | 0 | 0 |
| V6 Stored Cryptography | 13 | 5 | 4 | 0 | 4 |
| V7 Error Handling and Logging | 12 | 6 | 1 | 0 | 5 |
| V8 Data Protection | 15 | 4 | 4 | 0 | 7 |
| V9 Communication | 7 | 1 | 3 | 0 | 3 |
| V10 Malicious Code | 5 | 2 | 3 | 0 | 0 |
| V11 Business Logic | 8 | 3 | 1 | 0 | 4 |
| V12 Files and Resources | 15 | 10 | 2 | 0 | 3 |
| V13 API and Web Service | 13 | 7 | 5 | 0 | 1 |
| V14 Configuration | 23 | 10 | 6 | 0 | 7 |
| **Total** | **259** | **101** | **104** | **0** | **54** |

## V1 Architecture, Design and Threat Modeling

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V1.1.1 | Security is part of every stage of a secure development lifecycle | Open (issue to be filed) | CI runs sobelow, `mix deps.audit`, gitleaks and `scripts/check-hygiene`, but no secure lifecycle is written down. |
| V1.1.2 | Threat modeling for every design change | Open (issue to be filed) | The threat model exists now; nothing yet requires updating it with each design change. |
| V1.1.3 | User stories carry security constraints | Open (issue to be filed) | Design docs under `docs/designs/` do not require a security constraint per feature. |
| V1.1.4 | Trust boundaries, components and data flows are documented | Met | `docs/security/threat-model.md`. |
| V1.1.5 | High-level architecture and remote services have a security analysis | Met | `docs/security/threat-model.md` covers each boundary. Push providers and LiveKit are described as future boundaries. |
| V1.1.6 | Security controls are centralized and reused | Met | One authentication plug per API (`server/lib/narada_web/plugs/auth_plug.ex`, `admin_auth.ex`), one authorization module (`server/lib/narada/policy.ex`), one parameter parser (`server/lib/narada_web/params.ex`), one error catalog (`server/lib/narada_web/controllers/error_codes.ex`). |
| V1.1.7 | A secure coding checklist or policy for developers and testers | Open (issue to be filed) | `CONTRIBUTING.md` has no security checklist. |
| V1.2.1 | Components run under low-privilege OS accounts | Met | The image runs the release as `nobody` (`server/Dockerfile`). Accounts for Postgres and the object store belong to the operator. |
| V1.2.2 | Communication between components is authenticated | Met | Postgres by user and password in `DATABASE_URL`, object storage by signed requests (`server/lib/narada/storage/s3.ex`), the admin API by key, clients by JWT. |
| V1.2.3 | One vetted authentication mechanism with logging to detect abuse | Open (issue to be filed) | `Narada.Auth.verify_token/1` serves every client route, but failed authentication is not logged as an event. |
| V1.2.4 | All authentication paths have the same strength | Met | Every `/api/v1` route goes through `AuthPlug`; a socket ticket is issued only by an authenticated route (`server/lib/narada_web/router.ex`, `server/lib/narada_web/controllers/socket_ticket_controller.ex`). |
| V1.4.1 | Access control is enforced at trusted points, never on the client | Met | Checks run in the server: `Narada.Policy`, `Chat.member?/2`, `Ledger.authorized_at?/3` (`server/lib/narada/policy.ex`, `chat.ex`, `ledger.ex`). |
| V1.4.4 | One access control mechanism guards all protected data | Met | Controllers and channels call the same context functions, which check membership and policy. Socket joins check membership (`server/lib/narada_web/channels/room_channel.ex`). |
| V1.4.5 | Access control checks the feature or data item, not only the role | Met | `Policy.authorize/4` checks a named permission per action (`send`, `react`, `edit_own`, ...); roles only grant permissions (`server/lib/narada/policy.ex`). |
| V1.5.1 | Input and output handling rules by type, content and applicable law | Open (issue to be filed) | Wire types and limits are specified (`docs/openapi.yaml`), but there are no handling rules by content or by law. |
| V1.5.2 | No serialization of untrusted client data | Met | JSON only; other body types get `415` (`server/lib/narada_web/endpoint.ex`). The socket serializer is JSON. No `binary_to_term` on client data. |
| V1.5.3 | Input validation on a trusted service layer | Met | `NaradaWeb.Params` and `MessageParams` run on the server for HTTP and the socket (`server/lib/narada_web/params.ex`, `message_params.ex`). |
| V1.5.4 | Output encoding happens at the interpreter | Met | Responses are encoded by Jason; queries bind parameters through Ecto. |
| V1.6.1 | A written key management policy and key lifecycle | Open (issue to be filed) | No policy for the admin keys, the HS256 secret or `SECRET_KEY_BASE`. |
| V1.6.2 | Key material is held in a vault or behind an API | Open (issue to be filed) | Secrets are read from environment variables at boot (`server/config/runtime.exs`); there is no vault integration. |
| V1.6.3 | All keys are replaceable with a defined process | Open (issue to be filed) | Admin keys can be rotated by listing two at once (`server/lib/narada/config.ex`). The HS256 secret and `SECRET_KEY_BASE` have no overlap period, and no rotation process is documented. |
| V1.6.4 | Client-side secrets are treated as insecure | Met | Clients hold only a user JWT and a 60 second ticket. The admin key is for the host backend and is never put in an app (`docs/host-integration.md`). |
| V1.7.1 | One logging format and approach | Met | One Logger formatter with `request_id` and `admin_key_id` metadata (`server/config/config.exs`). |
| V1.7.2 | Logs are sent securely to a remote system | Open (issue to be filed) | Logs go to standard output. No guidance on shipping them. |
| V1.8.1 | Sensitive data is identified and classified | Met | `docs/security/threat-model.md`, "Assets". |
| V1.8.2 | Each protection level has stated requirements (encryption, retention, privacy) | Open (issue to be filed) | The assets list does not state encryption or retention requirements; see V6.1.1 and V8.3.8. |
| V1.9.1 | Communication between components is encrypted | Open (issue to be filed) | TLS to Postgres is not set up (`ssl: true` is commented out in `server/config/runtime.exs`), and an `http` object storage endpoint is accepted. |
| V1.9.2 | Components verify the other side of each connection | Open (issue to be filed) | Requests to an `https` object store verify the certificate (`server/lib/narada/storage/s3.ex`); the Postgres connection does not. |
| V1.10.1 | Source control with change tickets, access control and identifiable users | Open (issue to be filed) | Git and pull requests are used, but branch protection and change-ticket rules are not documented in the repository. |
| V1.11.1 | Components are documented by business or security function | Met | `docs/designs/client-api-v1.md` and `docs/security/threat-model.md`. |
| V1.11.2 | High-value flows share no unsynchronized state | Met | Authentication keeps no shared mutable state except the JWKS fetch throttle (`:atomics`, `server/lib/narada/auth.ex`); rate counters use `:ets.update_counter/4`; writes lock the room row. |
| V1.12.2 | Uploads are served as downloads or from an unrelated domain | Met | Files are served from the object store through presigned URLs. Only raster images, video and audio are inline; everything else is an attachment (`server/lib/narada/storage.ex`). |
| V1.14.1 | Components of different trust are separated by firewalls, gateways or proxies | Open (issue to be filed) | The README now requires a reverse proxy, but there is no network layout guidance for the database and object store. |
| V1.14.2 | Binaries are deployed to remote devices with signatures and verified endpoints | Not applicable | Narada does not deploy binaries to remote devices. Operators build the image from source (`server/Dockerfile`). |
| V1.14.3 | The build warns about out-of-date or insecure components | Met | `mix deps.audit` and `mix deps.get --check-locked` run in CI (`server/mix.exs`, `.github/workflows/ci.yml`). |
| V1.14.4 | The build verifies the secure deployment automatically | Met | CI builds the images, runs the smoke test and `server/scripts/ci/prod-config-check.sh` (`.github/workflows/ci.yml`). |
| V1.14.5 | Deployment is sandboxed, containerized or isolated | Met | Narada ships as a container image running as `nobody` (`server/Dockerfile`). Network isolation is the operator's. |
| V1.14.6 | No deprecated client-side technologies | Not applicable | Narada is a server and ships no client code. |

## V2 Authentication

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V2.1.1 | Passwords are at least 12 characters | Not applicable | Narada stores no passwords. Sign-in belongs to the host application (JWT or OIDC). |
| V2.1.2 | Passwords of 64 characters are allowed | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.3 | Passwords are not truncated | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.4 | Any printable Unicode character is allowed in passwords | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.5 | Users can change their password | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.6 | Password change needs the current and the new password | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.7 | Passwords are checked against breached passwords | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.8 | A password strength meter is provided | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.9 | No password composition rules | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.10 | No periodic rotation or password history | Not applicable | No passwords; sign-in belongs to the host. |
| V2.1.11 | Paste and password managers are allowed | Not applicable | No passwords and no sign-in page. |
| V2.1.12 | Users can temporarily reveal the password | Not applicable | No passwords and no sign-in page. |
| V2.2.1 | Anti-automation against credential testing and brute force | Open (issue to be filed) | Narada counts no failed authentication. The reverse proxy must limit failures per IP (threat model, decision D2; README, "Deployment"). |
| V2.2.2 | Weak authenticators are limited to secondary use | Not applicable | Narada offers no authenticators of its own; the host chooses them. |
| V2.2.3 | Users are notified of changes to authentication details | Not applicable | Narada holds no authentication details; the host owns them. |
| V2.3.1 | Initial passwords and activation codes are random and expire | Not applicable | Narada issues none. Admin keys are created by the operator. |
| V2.3.2 | Users can enroll authentication devices such as FIDO tokens | Not applicable | Sign-in belongs to the host. |
| V2.3.3 | Renewal instructions are sent before time-bound authenticators expire | Not applicable | Sign-in belongs to the host. |
| V2.4.1 | Passwords are salted and hashed with an approved function | Not applicable | No passwords. Admin keys are 256-bit random values stored only as SHA-256 hashes (`server/lib/narada_web/plugs/admin_auth.ex`). |
| V2.4.2 | Salt of at least 32 bits, unique per credential | Not applicable | No passwords. |
| V2.4.3 | PBKDF2 uses a high iteration count | Not applicable | PBKDF2 is not used. |
| V2.4.4 | bcrypt uses a work factor of at least 10 | Not applicable | bcrypt is not used. |
| V2.4.5 | An extra key derivation round with a secret salt | Not applicable | No passwords. |
| V2.5.1 | Initial activation or recovery secrets are not sent in clear text | Not applicable | Narada has no activation or recovery flow. |
| V2.5.2 | No password hints or knowledge-based questions | Not applicable | Narada has no recovery flow. |
| V2.5.3 | Credential recovery never reveals the current password | Not applicable | No passwords. |
| V2.5.4 | No shared or default accounts | Met | The admin API is off until a key is configured (`server/lib/narada_web/plugs/admin_auth.ex`). The reserved system user cannot sign in, because no token can carry its issuer (`server/priv/repo/migrations/20261201000001_create_users.exs`). |
| V2.5.5 | Users are told when an authentication factor changes | Not applicable | Narada holds no authentication factors. |
| V2.5.6 | Recovery uses a secure mechanism | Not applicable | Narada has no recovery flow; the host owns it. |
| V2.5.7 | Lost factors need identity proofing at enrollment level | Not applicable | Narada holds no factors. |
| V2.6.1 | Lookup secrets are single use | Not applicable | Narada issues no lookup secrets. |
| V2.6.2 | Lookup secrets have enough randomness | Not applicable | Narada issues no lookup secrets. |
| V2.6.3 | Lookup secrets resist offline attacks | Not applicable | Narada issues no lookup secrets. |
| V2.7.1 | Clear text out-of-band authenticators are not offered by default | Not applicable | Narada has no out-of-band authentication. |
| V2.7.2 | Out-of-band codes expire after 10 minutes | Not applicable | Narada has no out-of-band authentication. |
| V2.7.3 | Out-of-band codes are single use | Not applicable | Narada has no out-of-band authentication. |
| V2.7.4 | Out-of-band authenticator uses a secure independent channel | Not applicable | Narada has no out-of-band authentication. |
| V2.7.5 | Only a hash of the out-of-band code is kept | Not applicable | Narada has no out-of-band authentication. |
| V2.7.6 | Out-of-band codes come from a secure random generator | Not applicable | Narada has no out-of-band authentication. |
| V2.8.1 | Time-based OTPs have a defined lifetime | Not applicable | Narada has no OTP authentication. |
| V2.8.2 | OTP verification keys are highly protected | Not applicable | Narada has no OTP authentication. |
| V2.8.3 | Approved algorithms generate and verify OTPs | Not applicable | Narada has no OTP authentication. |
| V2.8.4 | A time-based OTP works once per validity period | Not applicable | Narada has no OTP authentication. |
| V2.8.5 | A reused OTP is logged, rejected and notified | Not applicable | Narada has no OTP authentication. |
| V2.8.6 | A physical OTP generator can be revoked | Not applicable | Narada has no OTP authentication. |
| V2.8.7 | Biometric authenticators are only secondary factors | Not applicable | Narada has no biometric authentication. |
| V2.9.1 | Verification keys for cryptographic authenticators are stored securely | Not applicable | Narada has no cryptographic authenticators of its own. |
| V2.9.2 | Challenge nonces are at least 64 bits | Not applicable | Narada has no challenge-response authentication. |
| V2.9.3 | Approved algorithms for cryptographic authenticators | Not applicable | Narada has no cryptographic authenticators of its own. |
| V2.10.1 | Service credentials are not static passwords, API keys or shared accounts | Open (issue to be filed) | The database password, object store keys and admin keys are static secrets from the environment. |
| V2.10.2 | Service passwords are not default accounts | Met | No default credentials are built in. Boot raises without `DATABASE_URL` and `SECRET_KEY_BASE`, and without an HS256 secret of 32 bytes in hs256 mode (`server/config/runtime.exs`, `server/lib/narada/config.ex`). Compose literals are development-only (README). |
| V2.10.3 | Credentials Narada verifies are stored to resist offline attacks | Met | Admin keys are kept only as SHA-256 hashes of 256-bit random values. The other secrets are inputs Narada must present to other systems, so they live in the environment. |
| V2.10.4 | Secrets are not in source code or repositories | Met | Secrets come from the environment (`server/config/runtime.exs`); gitleaks and `scripts/check-hygiene` run in CI. The dev and test literals are fixed development values. |

## V3 Session Management

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V3.1.1 | Session tokens never appear in URLs | Met | The user token is in the `Authorization` header and the socket ticket in the `Sec-WebSocket-Protocol` header (`docs/protocol/realtime.md`). `token` and `ticket` are also filtered from logged parameters (`server/config/config.exs`). |
| V3.2.1 | A new session token is issued on authentication | Not applicable | Narada has no sign-in. The host issues the token. |
| V3.2.2 | Session tokens carry at least 64 bits of entropy | Not applicable | Narada keeps no server-side sessions; user tokens come from the host. |
| V3.2.3 | Session tokens are kept in the browser securely | Not applicable | Narada sets no browser state. How an app stores its token is the app's concern. |
| V3.2.4 | Tokens are generated with approved algorithms | Met | The tokens Narada issues are socket tickets (`Phoenix.Token`, HMAC-SHA256) and optional hs256 tokens (`server/lib/narada/socket_ticket.ex`, `server/lib/narada/auth.ex`). |
| V3.3.1 | Logout and expiry invalidate the session token | Open (issue to be filed) | Expiry is enforced. Logging out a device does not invalidate the JWT, and nothing revokes a token before `exp` except suspending the user. |
| V3.3.2 | Re-authentication happens periodically and after idle periods | Not applicable | Staying signed in is the host's decision. Narada enforces each token's `exp`. |
| V3.3.3 | Option to end other sessions after a password change | Not applicable | No passwords. |
| V3.3.4 | Users can view and end their active sessions and devices | Open (issue to be filed) | `GET /api/v1/devices` lists devices, but a user can revoke only the current device (`DELETE /api/v1/devices/current`). |
| V3.4.1 | Session cookies have `Secure` | Not applicable | Narada sets no session cookie on the API. Only the development-only `/dev` dashboard uses one (`server/lib/narada_web/router.ex`). |
| V3.4.2 | Session cookies have `HttpOnly` | Not applicable | No session cookie on the API. |
| V3.4.3 | Session cookies have `SameSite` | Not applicable | No session cookie on the API. |
| V3.4.4 | Session cookies use the `__Host-` prefix | Not applicable | No session cookie on the API. |
| V3.4.5 | Session cookies set the narrowest path | Not applicable | No session cookie on the API. |
| V3.5.1 | Users can revoke OAuth tokens of linked applications | Not applicable | Narada links no applications. |
| V3.5.2 | Sessions use tokens rather than static API secrets | Met | Users authenticate with expiring JWTs and 60 second tickets. The admin key is a static secret by design, for the trusted host backend (threat model, B2). |
| V3.5.3 | Stateless tokens resist tampering, replay and key substitution | Open (issue to be filed) | Signature, algorithm, issuer, audience and expiry are checked (`server/lib/narada/auth.ex`), but a socket ticket is not single-use and can be replayed for 60 seconds. |
| V3.7.1 | A valid session is required before sensitive actions | Met | Every `/api/v1` route is behind `AuthPlug` and every `/admin/v1` route behind `AdminAuth` (`server/lib/narada_web/router.ex`). `GET /health` returns no data. |

## V4 Access Control

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V4.1.1 | Access control rules are enforced on a trusted layer | Met | Server-side in `Narada.Policy` and the context modules (`server/lib/narada/policy.ex`, `chat.ex`, `attachments.ex`). |
| V4.1.2 | Users cannot change the attributes access control uses | Met | The acting user comes from the verified token; role, membership and room state come from Postgres and change only through the policy-checked routes or the admin API. |
| V4.1.3 | Least privilege | Met | Members reach only rooms they belong to and actions their permissions allow. Direct rooms have fixed membership (`server/lib/narada/policy.ex`). |
| V4.1.5 | Access control fails securely | Met | Denials return an error object and no data; an unrecognised failure reason returns `500`, not success; a rejected token is `401` (`server/lib/narada_web/controllers/error_codes.ex`, `plugs/auth_plug.ex`). |
| V4.2.1 | Protection against insecure direct object references | Met | Rooms, messages, uploads and attachments are checked against the caller's membership or ownership. A non-member gets `room_not_found`, the same as a missing room (`server/lib/narada/chat.ex`, `attachments.ex`, `controllers/error_codes.ex`). |
| V4.2.2 | Strong anti-CSRF; anti-automation on unauthenticated functions | Met | Credentials travel in `Authorization`, never in a cookie, and CORS allows no credentials (`server/lib/narada_web/plugs/cors.ex`). The only unauthenticated route is `GET /health`. |
| V4.3.1 | Administrative interfaces use multi-factor authentication | Not applicable | There is no human admin interface. The admin API is machine to machine with a key held by the host backend. |
| V4.3.2 | No directory browsing or file metadata exposure | Met | The endpoint serves no static files (`server/lib/narada_web/endpoint.ex`); unknown paths return a JSON `404`. |
| V4.3.3 | Step-up authorization or segregation of duties for high-value systems | Not applicable | Narada does not process transactions with fraud risk. Admin and user actions already use separate credentials and routes. |

## V5 Validation, Sanitization and Encoding

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V5.1.1 | Defense against HTTP parameter pollution | Met | Body, path and query values are read from separate maps and never merged from `conn.params` (`server/lib/narada_web/params.ex`). |
| V5.1.2 | Defense against mass assignment | Met | Each action reads named fields; changesets cast an explicit list (`server/lib/narada_web/params.ex`, `server/lib/narada/devices/device.ex`). |
| V5.1.3 | Input is validated by allow lists | Met | Typed parsers, enum allow-lists and a strict lowercase UUID check (`server/lib/narada_web/params.ex`). |
| V5.1.4 | Structured data is typed and validated for characters, length and pattern | Met | `Params` and `MessageParams` enforce types, lengths and bounds; `docs/openapi.yaml` documents the same shapes. See V13.2.2 for the schema-validation gap. |
| V5.1.5 | Redirects go only to allowed destinations | Not applicable | Narada has no redirect feature. `ForceSSL` redirects HTTP to HTTPS on the same host and path. |
| V5.2.1 | Untrusted HTML is sanitized | Not applicable | Narada accepts no HTML. Message bodies are stored as text; clients must render them as text. |
| V5.2.2 | Unstructured data is limited in characters and length | Met | Message body, `custom`, filenames and frames have size limits, and input must be valid JSON text (`server/lib/narada/limits.ex`, `server/lib/narada_web/endpoint.ex`). |
| V5.2.3 | Input is sanitized before it reaches mail systems | Not applicable | Narada sends no mail. |
| V5.2.4 | No `eval` or dynamic code execution | Met | No `Code.eval*` or dynamic code from input in `server/lib`. |
| V5.2.5 | Protection against template injection | Not applicable | Narada renders no templates; responses are JSON. |
| V5.2.6 | Protection against SSRF | Met | The server makes requests only to the configured object store and OIDC issuer. No client-supplied URL is fetched; `avatar_url` is stored, not fetched (`server/lib/narada/storage/s3.ex`, `server/lib/narada/accounts.ex`). |
| V5.2.7 | User-supplied SVG is sanitized, disabled or sandboxed | Met | Narada never serves uploads itself; SVG is always served as an attachment (`server/lib/narada/storage.ex`). |
| V5.2.8 | Scriptable content such as Markdown, CSS or XSL is sandboxed | Not applicable | Narada does not interpret message content. |
| V5.3.1 | Output encoding fits the context | Met | JSON through Jason; the one header built from user text, `Content-Disposition`, is encoded (`server/lib/narada/storage.ex`). |
| V5.3.2 | Output encoding keeps the character set | Met | JSON is UTF-8 end to end; non-ASCII filenames use RFC 5987 encoding (`server/lib/narada/storage.ex`). |
| V5.3.3 | Context-aware output escaping against XSS | Not applicable | Narada emits no HTML. Escaping message text is the client's job. |
| V5.3.4 | Database queries are parameterized | Met | Ecto with bound parameters; `fragment/1` calls take bound values (`server/lib/narada/chat.ex`, `server/lib/narada/ledger/verify.ex`). |
| V5.3.5 | Escaping where parameters are not possible | Met | No query is built from strings. The search `ILIKE` pattern is escaped and bound (`server/lib/narada/chat.ex`). |
| V5.3.6 | Protection against JSON injection and eval | Met | JSON is decoded by Jason and never evaluated. |
| V5.3.7 | Protection against LDAP injection | Not applicable | No LDAP. |
| V5.3.8 | Protection against OS command injection | Met | No OS commands are run from `server/lib`. |
| V5.3.9 | Protection against file inclusion | Met | No file is read or included from client input. |
| V5.3.10 | Protection against XPath and XML injection | Not applicable | No XML is parsed. |
| V5.4.1 | Memory-safe strings and pointer handling | Not applicable | Elixir on the BEAM manages memory; Narada has no native code. |
| V5.4.2 | Format strings do not take hostile input | Not applicable | No format-string interfaces are used with input. |
| V5.4.3 | Range checks prevent integer overflow | Met | Integers are bounded to 2^53-1 and checked against ranges (`server/lib/narada_web/params.ex`). |
| V5.5.1 | Serialized objects have integrity checks | Not applicable | Narada deserializes no objects from clients. Tickets and cursors are signed. |
| V5.5.2 | XML parsers disable external entities | Not applicable | Narada parses no XML. |
| V5.5.3 | Deserialization of untrusted data is avoided | Met | JSON only through Jason; no `binary_to_term` on external data. |
| V5.5.4 | `JSON.parse` rather than `eval` in JavaScript backends | Not applicable | The backend is Elixir. |

## V6 Stored Cryptography

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V6.1.1 | Regulated private data is encrypted at rest | Open (issue to be filed) | Narada does not encrypt message bodies, profiles or push tokens in Postgres. Disk and backup encryption is the operator's duty and is not documented. |
| V6.1.2 | Regulated health data is encrypted at rest | Not applicable | Narada holds no structured health records. Message bodies are covered by V6.1.1. |
| V6.1.3 | Regulated financial data is encrypted at rest | Not applicable | Narada holds no financial records. Message bodies are covered by V6.1.1. |
| V6.2.1 | Cryptographic modules fail securely | Met | Token verification returns an error on any failure and the request is refused (`server/lib/narada/auth.ex`, `socket_ticket.ex`). Narada does not use encryption, so there is no padding oracle. |
| V6.2.2 | Proven algorithms and libraries, no custom cryptography | Met | Joken, JOSE, oidcc, `Phoenix.Token`, `:crypto` and SigV4 signing through Req. |
| V6.2.3 | IVs, cipher configuration and block modes are secure | Not applicable | Narada encrypts nothing itself. |
| V6.2.4 | Algorithms, key lengths and modes can be swapped at any time | Open (issue to be filed) | The admin key hash, ticket signing and hs256 are fixed in code. Only the oidc algorithm list is configurable. |
| V6.2.5 | No insecure modes, ciphers or weak hashes | Met | None are used for secrets or tokens. MD5 appears only in the S3 `Content-MD5` upload check, next to a stored SHA-256 (`server/lib/narada/attachments.ex`). |
| V6.2.6 | Nonces and IVs are not reused with a key | Not applicable | Narada encrypts nothing itself. |
| V6.3.1 | Unguessable values come from a CSPRNG | Met | Ids are random UUIDs from Ecto, and the token `jti` and upload ids use `:crypto.strong_rand_bytes/1` or `Ecto.UUID.generate/0`. |
| V6.3.2 | Random GUIDs are version 4 from a CSPRNG | Met | Ecto generates ids with `Ecto.UUID.generate/0` (`binary_id` primary keys in `server/priv/repo/migrations/`). |
| V6.4.1 | A secrets manager creates, stores and destroys secrets | Open (issue to be filed) | Secrets are environment variables; no manager is integrated. |
| V6.4.2 | Key material stays in an isolated module such as a vault | Open (issue to be filed) | The HS256 secret, the object store secret and `SECRET_KEY_BASE` are held in application memory. |

## V7 Error Handling and Logging

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V7.1.1 | No credentials or payment details in logs | Met | The `Authorization` header is not logged. `token`, `ticket`, `body` and `custom` are filtered from logged parameters (`server/config/config.exs`). Only the admin key id is logged. |
| V7.1.2 | No other sensitive data in logs | Met | Production logs at `info`; request parameters are logged at `debug` only, and the sensitive ones are filtered anyway (`server/config/prod.exs`, `server/config/config.exs`). |
| V7.1.3 | Security events are logged: authentication, access control, input validation failures | Open (issue to be filed) | They appear only as a status in the request log, with no event of their own. |
| V7.1.4 | Each log event allows a detailed timeline | Open (issue to be filed) | Entries carry time and `request_id`, but not the user id. |
| V7.2.1 | All authentication decisions are logged | Open (issue to be filed) | Rejected tokens are not logged as events (`server/lib/narada_web/plugs/auth_plug.ex`). |
| V7.2.2 | All failed access control decisions are logged | Open (issue to be filed) | A denial returns an error and is not logged as a security event. |
| V7.3.1 | Logs are protected against injection | Met | Log messages are fixed text or `inspect/2` output with limits (`server/lib/narada_web/controllers/error_codes.ex`). |
| V7.3.3 | Security logs are protected from access and change | Open (issue to be filed) | Logs go to standard output; their protection is outside Narada and not documented. |
| V7.3.4 | Time sources are synchronized | Not applicable | Narada uses the host clock. Synchronizing it is the operator's duty. Stored timestamps are UTC. |
| V7.4.1 | A generic message for unexpected errors, with an id | Met | Messages are fixed catalog strings; the `X-Request-Id` response header is the id to quote (`server/lib/narada_web/controllers/error_json.ex`, `plugs/cors.ex`). |
| V7.4.2 | Exception handling across the codebase | Met | Controllers return `{:error, reason}` to `FallbackController`; a test checks that every reason maps to a code (`server/lib/narada_web/controllers/fallback_controller.ex`). |
| V7.4.3 | A last-resort error handler | Met | Phoenix `render_errors` renders any uncaught exception as a JSON error (`server/config/config.exs`). |

## V8 Data Protection

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V8.1.1 | Sensitive data is not cached by server components | Met | Responses carry Plug's default `Cache-Control: max-age=0, private, must-revalidate`; ticket responses are `no-store` (`server/lib/narada_web/controllers/socket_ticket_controller.ex`). |
| V8.1.2 | Temporary copies of sensitive data are protected or purged | Met | Narada keeps no cache of message content outside Postgres; in-memory state is presence and rate counters. |
| V8.1.3 | Requests carry the minimum parameters | Met | No cookies or hidden state; bodies hold only the fields in `docs/openapi.yaml`. |
| V8.1.4 | Abnormal request volumes are detected and alerted | Open (issue to be filed) | Four per-user limits exist; there is no detection or alerting. |
| V8.2.1 | Anti-caching headers on sensitive data | Met | As V8.1.1. |
| V8.2.2 | Browser storage holds no sensitive data | Not applicable | Narada sets no browser storage; that is the app's concern. |
| V8.2.3 | Authenticated data is cleared from the client after a session ends | Not applicable | Client behavior; Narada ships no client. |
| V8.3.1 | No sensitive data in query strings | Open (issue to be filed) | `GET /rooms/{room_id}/search` takes the search term in the query string (`q`). |
| V8.3.2 | Users can delete or export their data on demand | Open (issue to be filed) | There is no per-user export or erasure route. |
| V8.3.3 | Clear notice and opt-in consent for personal data | Not applicable | The host application collects the data and owns notice and consent. |
| V8.3.4 | Sensitive data is identified and handled by policy | Open (issue to be filed) | Assets are listed in the threat model; no data handling policy exists. |
| V8.3.5 | Access to sensitive data is audited | Open (issue to be filed) | Reads of messages and profiles are not audited. |
| V8.3.6 | Sensitive data in memory is overwritten | Not applicable | Not possible to control on the BEAM. |
| V8.3.7 | Sensitive data that must be encrypted is encrypted with approved algorithms | Open (issue to be filed) | As V6.1.1. |
| V8.3.8 | Old sensitive data is deleted by retention class | Open (issue to be filed) | Attachments can expire (`NARADA_ATTACHMENT_RETENTION_DAYS`) and sync entries are pruned, but messages and profiles have no retention setting. |

## V9 Communication

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V9.1.1 | TLS for all client connections, no fallback | Met | `NARADA_FORCE_SSL` is on by default; plain HTTP is redirected and HSTS is sent (`server/lib/narada_web/plugs/force_ssl.ex`). TLS ends at the reverse proxy. |
| V9.1.2 | Only strong cipher suites are enabled | Not applicable | Narada does not terminate TLS. The reverse proxy sets cipher suites. |
| V9.1.3 | Only TLS 1.2 and 1.3 are enabled | Not applicable | Narada does not terminate TLS. The reverse proxy sets protocol versions. |
| V9.2.1 | Connections use trusted certificates | Open (issue to be filed) | Object store requests verify certificates for `https` (`server/lib/narada/storage/s3.ex`); Postgres connections, `http` object stores and the OIDC issuer fetch are not set to verify. |
| V9.2.2 | All inbound and outbound connections are encrypted | Open (issue to be filed) | Postgres TLS is not set up, an `http` object store endpoint is accepted, and Erlang distribution is not encrypted by Narada. |
| V9.2.3 | Encrypted connections to external systems are authenticated | Open (issue to be filed) | Object store requests are SigV4-signed, but Narada does not set or test certificate verification for the OIDC issuer (it relies on library defaults) or for Postgres. |
| V9.2.4 | Certificate revocation checking such as OCSP stapling | Not applicable | Narada does not terminate TLS. The reverse proxy does. |

## V10 Malicious Code

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V10.2.1 | No unauthorized phone-home or data collection | Met | Outbound connections go only to the configured Postgres, object store and OIDC issuer. No telemetry is sent. |
| V10.2.2 | No excessive privacy permissions | Not applicable | Narada is a server with no device permissions. |
| V10.3.1 | Auto-update uses secure, signed channels | Not applicable | Narada has no auto-update. |
| V10.3.2 | Integrity protection; no code from untrusted sources | Met | `mix.lock` pins every dependency with a checksum and CI runs `mix deps.get --check-locked`. Nothing is loaded from outside the release at run time. |
| V10.3.3 | Protection against subdomain takeover | Not applicable | Narada owns no DNS entries. |

## V11 Business Logic

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V11.1.1 | Flows run in step order | Met | An upload moves from `allocated` to `verified` to `attached`, and each step checks the state (`server/lib/narada/attachments.ex`). |
| V11.1.2 | Flows are processed in realistic human time | Not applicable | No Narada flow treats speed as a signal; abuse is limited by rate limits instead. |
| V11.1.3 | Per-user limits on business actions | Open (issue to be filed) | Only `send`, `reaction`, `upload` and `typing` are limited. Limits on every client route are planned (Group 7 of the client platform design). |
| V11.1.4 | Anti-automation against excessive calls | Open (issue to be filed) | Reads, sync, receipts, presence and socket tickets are unlimited, and failed authentication is limited only by the reverse proxy. |
| V11.1.5 | Business limits from threat modeling | Met | Body, `custom`, frame, page, member, file count and upload limits are fixed or configurable and reported by `GET /api/v1/server` (`server/lib/narada/limits.ex`). |
| V11.1.6 | No time-of-check to time-of-use races | Met | Writes lock the room row and allocate sequences in one transaction; operations are idempotent by id and fingerprint (`server/lib/narada/attachments.ex`, `server/lib/narada/ledger.ex`). |
| V11.1.7 | Monitoring for unusual business activity | Open (issue to be filed) | None. |
| V11.1.8 | Configurable alerting on automated attacks | Open (issue to be filed) | None. |

## V12 Files and Resources

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V12.1.1 | Large files are not accepted | Met | The upload size cap (`NARADA_UPLOAD_MAX_BYTES`, default 25 MiB) is signed into the presigned URL as `content-length` (`server/lib/narada/limits.ex`, `server/lib/narada/storage/s3.ex`). |
| V12.1.2 | Compressed files are checked against size and count limits | Not applicable | Narada never decompresses uploads. |
| V12.1.3 | Per-user file quota and file count | Open (issue to be filed) | Only a rate limit and 10 files per request; no storage quota. |
| V12.2.1 | File type is validated from the file's content | Open (issue to be filed) | Only the declared content type is checked against the allowed list and against the stored object's type header. |
| V12.3.1 | Filenames are not used by the filesystem or for path building | Met | Object keys are generated from ids and carry no filename (`server/lib/narada/media.ex`). |
| V12.3.2 | Filenames cannot read or change local files | Met | Narada keeps no local files for uploads; the key has no client text. |
| V12.3.3 | Filenames cannot trigger remote file inclusion or SSRF | Met | A filename is stored and echoed in a header; it is never fetched. |
| V12.3.4 | Protection against reflective file download | Met | Downloads use a presigned URL whose `Content-Disposition` is built from a sanitized fallback and an encoded name (`server/lib/narada/storage.ex`). |
| V12.3.5 | File metadata is not passed to OS commands | Met | No OS commands are run. |
| V12.3.6 | No code from untrusted sources | Met | Dependencies come from Hex and are locked by checksum (`server/mix.lock`). |
| V12.4.1 | Untrusted files are stored outside the web root | Met | Uploads go to object storage, not to the server's disk. |
| V12.4.2 | Untrusted files are scanned for malware | Open (issue to be filed) | No scanning. |
| V12.5.1 | The web tier serves only specific file extensions | Not applicable | Narada serves no files from disk. |
| V12.5.2 | Direct requests to uploads never run as HTML or JavaScript | Met | Only raster images, video and audio are inline; other types, including `text/html` if an operator allows it, are served as attachments with the declared type (`server/lib/narada/storage.ex`). |
| V12.6.1 | The server may send requests only to allow-listed systems | Met | Outbound requests go to the configured object store, OIDC issuer and database. No client input chooses a target. |

## V13 API and Web Service

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V13.1.1 | All components parse URIs and files the same way | Met | One stack (Bandit, Plug, Phoenix) parses every request. |
| V13.1.3 | API URLs expose no secrets | Met | Tokens and tickets are never in URLs. See V8.3.1 for the search term. |
| V13.1.4 | Authorization at the route and at the resource | Met | Route pipelines require a token or key, and each resource is checked for membership or ownership (`server/lib/narada_web/router.ex`, `server/lib/narada/chat.ex`). |
| V13.1.5 | Unexpected content types are rejected | Met | Only JSON bodies parse (`415`); the `:accepts` plug answers `406` (`server/lib/narada_web/endpoint.ex`, `router.ex`). |
| V13.2.1 | HTTP methods fit the action | Met | Routes are declared per verb, and admin routes are separate (`server/lib/narada_web/router.ex`). |
| V13.2.2 | JSON schema validation before accepting input | Open (issue to be filed) | Request bodies are checked by hand-written parsers, not by JSON Schema. The OpenAPI schemas are checked against responses in tests only. |
| V13.2.3 | CSRF protection for cookie-using REST services | Not applicable | The API uses no cookies. |
| V13.2.5 | The incoming `Content-Type` is checked | Met | `Plug.Parsers` accepts JSON only and raises `415` otherwise (`server/lib/narada_web/endpoint.ex`). |
| V13.2.6 | Headers and payload are trustworthy in transit | Met | TLS is enforced by `ForceSSL` and the reverse proxy; the socket uses `wss`. |
| V13.3.1 | XSD validation for SOAP and XML | Not applicable | Narada has no SOAP or XML interface. |
| V13.3.2 | WS-Security signing of SOAP payloads | Not applicable | Narada has no SOAP interface. |
| V13.4.1 | Query allow list or depth limits for GraphQL | Not applicable | Narada has no GraphQL interface. |
| V13.4.2 | Authorization in the business layer for GraphQL | Not applicable | Narada has no GraphQL interface. |

## V14 Configuration

| ID | Requirement | Status | Where or why |
|---|---|---|---|
| V14.1.1 | Build and deployment are automated and repeatable | Met | CI and the Docker build (`.github/workflows/ci.yml`, `server/Dockerfile`). |
| V14.1.2 | Compiler flags enable memory protections | Not applicable | Narada has no native code to compile. |
| V14.1.3 | Server configuration is hardened per the framework's advice | Open (issue to be filed) | No hardening guide. The README "Deployment" section covers the proxy only. |
| V14.1.4 | Redeployment is automated and documented | Met | The image and Compose file rebuild the stack and migrations run before the server listens (README, "Quickstart"). |
| V14.2.1 | Components are up to date, with a dependency checker | Met | `mix deps.audit` runs in CI (`server/mix.exs`). |
| V14.2.2 | Unneeded features and samples are removed | Met | The LiveDashboard route exists only in development (`server/lib/narada_web/router.ex`, `server/config/dev.exs`). |
| V14.2.3 | Externally hosted assets use subresource integrity | Not applicable | Narada serves no web assets. |
| V14.2.4 | Third-party components come from trusted repositories | Met | Hex packages locked in `server/mix.lock`; base images from the official Elixir and Debian repositories; Compose images pinned by digest. |
| V14.2.5 | A software bill of materials is maintained | Open (issue to be filed) | None. `server/mix.lock` lists the Elixir dependencies only. |
| V14.2.6 | Third-party libraries are sandboxed or encapsulated | Open (issue to be filed) | They are not. |
| V14.3.2 | Debug modes are off in production | Met | `debug_errors` is set only in `server/config/dev.exs`; production logs at `info`. |
| V14.3.3 | Responses expose no detailed version information | Met | No `Server` header is set; `server_version` is returned only to authenticated users. |
| V14.4.1 | Every response has a `Content-Type` | Met | JSON responses are sent with `application/json`; errors, including parser and routing errors, are rendered as JSON (`server/config/config.exs`). Empty `204` responses have no body. |
| V14.4.2 | API responses carry `Content-Disposition: attachment` | Open (issue to be filed) | Not set. |
| V14.4.3 | A Content Security Policy header | Not applicable | Narada serves no HTML, so a CSP has nothing to restrict. |
| V14.4.4 | `X-Content-Type-Options: nosniff` on all responses | Open (issue to be filed) | Not set. |
| V14.4.5 | `Strict-Transport-Security` on all responses and subdomains | Open (issue to be filed) | HSTS is sent on HTTPS responses by `Plug.SSL`, without `includeSubdomains` (`server/lib/narada_web/plugs/force_ssl.ex`). |
| V14.4.6 | A suitable `Referrer-Policy` | Not applicable | Narada serves no HTML, and no URL holds a secret except the search term (V8.3.1). |
| V14.4.7 | Content cannot be embedded in third-party sites | Not applicable | Narada serves no HTML to frame. |
| V14.5.1 | Only the HTTP methods in use are accepted, and others are logged or alerted | Open (issue to be filed) | Unrouted methods get `404` and appear in the request log, with no alert. |
| V14.5.2 | The `Origin` header is not used for authentication or access control | Met | `Origin` drives only CORS and the socket origin check; authentication uses tokens and tickets (`server/lib/narada_web/plugs/cors.ex`, `server/config/runtime.exs`). |
| V14.5.3 | CORS uses a strict allow list | Met | `NARADA_ALLOWED_ORIGINS` is empty by default; an origin is allowed only if listed, or if the operator sets `*`; credentials are never allowed (`server/lib/narada_web/plugs/cors.ex`). |
| V14.5.4 | Headers added by a trusted proxy are authenticated | Not applicable | Narada reads no authentication from proxy headers. `X-Forwarded-Proto` only decides the HTTPS redirect. |
