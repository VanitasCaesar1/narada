# Contributing to Narada

Thanks for helping. Narada is pre-0.1, so please open an issue to discuss a larger change before you write it.

## Sign-off (DCO)

Narada uses the [Developer Certificate of Origin](https://developercertificate.org/). There is no CLA. Sign every commit with `git commit -s`, which adds a line like this:

```
Signed-off-by: Your Name <you@example.com>
```

By signing off you certify that you wrote the change or have the right to submit it under the project's license.

## Pull requests

- One change per pull request: a feature, a fix, a refactor or a docs change. Do not mix them.
- Keep it small enough to review in one sitting.
- Every commit builds and passes the checks. The subject line says what changed, in at most 72 characters.
- Describe what changed and why, and what you ran.

## Checks

Run these in `server/` before you open a pull request. They need a local Postgres (see below):

```sh
mix check
```

`mix check` compiles with warnings as errors, checks formatting and unused dependencies, runs Sobelow and `deps.audit`, then runs the test suite. CI runs the same checks.

## Migrations are append-only

Never edit a migration that has been merged. Add a new one. The migration set must also roll back and migrate again cleanly.

## Running tests with a local Postgres

The tests need a PostgreSQL server (15 or newer). From `server/`:

```sh
docker run -d --name narada-test-db -p 5432:5432 -e POSTGRES_PASSWORD=postgres postgres:17
mix deps.get
mix test
```

The `test` alias drops, creates and migrates the test database on every run. The connection settings are in `config/test.exs`. Stop the container with `docker rm -f narada-test-db` when you are done.

## Secrets

Never commit credentials, keys, `.env` files or personal paths and addresses. The repository runs a secret scan and a hygiene check in CI (`scripts/check-hygiene`).
