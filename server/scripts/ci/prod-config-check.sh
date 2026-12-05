#!/usr/bin/env bash
# Checks that the prod runtime config boots with the minimal required env, and
# that it refuses to boot without PHX_HOST.
#
# The required env is listed only here and in the configuration table of the
# plan (4.9). Update this script in every step that changes the required env.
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

mix deps.get --only prod

out="$(mix run --no-start -e 'IO.puts(:ok)')"
echo "$out" | tail -n 1 | grep -qx ok

if env -u PHX_HOST mix run --no-start -e 'IO.puts(:ok)' >/dev/null 2>&1; then
  echo "prod-config-check: boot succeeded without PHX_HOST, expected failure" >&2
  exit 1
fi

echo "prod-config-check: ok"
