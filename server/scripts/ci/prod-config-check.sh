#!/usr/bin/env bash
# Checks that the prod runtime config boots with the minimal required env, and
# that it refuses to boot without PHX_HOST or with an invalid operator limit.
#
# The required env is listed here and in the Configuration table of the root
# README; keep them in step.
set -euo pipefail

cd "$(dirname "$0")/../.."

export MIX_ENV=prod
export DATABASE_URL="ecto://postgres:postgres@localhost/narada_prod_check"
export SECRET_KEY_BASE="prod-config-check-secret-key-base-prod-config-check-secret-key-base-0123456789"
export PHX_HOST="chat.example.test"
export NARADA_AUTH_MODE="hs256"
export NARADA_HS256_SECRET="prod-config-check-hs256-secret-0123456789"
export NARADA_ATTACHMENT_RETENTION_DAYS="30"
export NARADA_ADMIN_API_KEYS="ci:$(printf %s prod-config-check-admin-key | shasum -a 256 | cut -d' ' -f1)"
export NARADA_ADMIN_TOKEN_MINT="true"
export NARADA_UPLOAD_MAX_BYTES="104857600"
export NARADA_UPLOAD_ALLOWED_TYPES="image/png, Application/PDF"
export NARADA_RATE_LIMIT_SEND="120"
export NARADA_RATE_LIMIT_REACTION="0"
export NARADA_RATE_LIMIT_UPLOAD="5"
export NARADA_RATE_LIMIT_TYPING="10000"
export NARADA_RATE_LIMIT_READ="900"
export NARADA_RATE_LIMIT_WRITE="0"
export NARADA_RATE_LIMIT_SYNC="240"
export NARADA_RATE_LIMIT_SOCKET_TICKET="15"
export NARADA_RATE_LIMIT_RECEIPT="1200"
export NARADA_RATE_LIMIT_PRESENCE="30"

mix deps.get --only prod

out="$(mix run --no-start -e 'IO.puts(:ok)')"
echo "$out" | tail -n 1 | grep -qx ok

# Every operator limit is read from its variable.
mix run --no-start -e '
  limits = Narada.Limits
  ok =
    limits.upload_max_bytes() == 104_857_600 and
      limits.upload_allowed_types() == ["image/png", "application/pdf"] and
      limits.rate_limits() == %{
        send: 120,
        reaction: 0,
        upload: 5,
        typing: 10_000,
        read: 900,
        write: 0,
        sync: 240,
        socket_ticket: 15,
        receipt: 1200,
        presence: 30
      }

  unless ok, do: raise("operator limits were not read from the environment")
  IO.puts(:ok)
' | tail -n 1 | grep -qx ok

if env NARADA_UPLOAD_MAX_BYTES=abc mix run --no-start -e 'IO.puts(:ok)' >/dev/null 2>&1; then
  echo "prod-config-check: boot succeeded with NARADA_UPLOAD_MAX_BYTES=abc, expected failure" >&2
  exit 1
fi

if env -u PHX_HOST mix run --no-start -e 'IO.puts(:ok)' >/dev/null 2>&1; then
  echo "prod-config-check: boot succeeded without PHX_HOST, expected failure" >&2
  exit 1
fi

echo "prod-config-check: ok"
