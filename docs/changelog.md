# Changelog

Every change to the `/api/v1` and `/admin/v1` contract is recorded under its feature level.
`GET /api/v1/server` reports the current `feature_level`. A level grows by one with each
additive change inside v1; a breaking change waits for `/api/v2`.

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
