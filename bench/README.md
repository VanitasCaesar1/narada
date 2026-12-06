# Narada load harness

A separate Mix project that measures a running Narada server from outside. It opens real
WebSocket connections (Phoenix V2 frames) and makes real HTTP requests, with one Elixir process
per simulated user, so one load machine can hold 25,000 users. It is not part of the server
release: its only dependencies are `mint_web_socket`, `req` and `jason`.

Each run creates its own users, rooms and tokens through the admin API, ramps up connections,
then holds the send rate of the load profile and writes a JSON report.

## Goal 6 targets

The targets are fixed. They do not move with a baseline. The server runs on a 4 vCPU, 8 GB
machine with Postgres on the same machine.

| Measure | Target |
|---|---|
| Connected users, each holding inbox, presence and one room channel | 25,000 |
| Sends per second, sustained, under the load profile | 1,000 |
| Send to receive, same region, at that load | under 50 ms at the median, under 150 ms at p99 |
| Server memory (RSS) at 25,000 connections | under 4 GB |
| Complete first sync of an account with 1,000 rooms, all pages | under 2 seconds, for the slowest run |

A report that misses a target is recorded at the measured number with a tracking issue.

## The load profile

| Setting | Value |
|---|---|
| Send transport | HTTP `POST /api/v1/rooms/:room_id/messages` |
| Room mix | 70 % of the users in direct chats, 30 % in groups of 3 to 20 members; each user is in exactly one room; the report records the mix |
| Receipts | each recipient sends a delivered receipt per message, and a read receipt every 10 seconds per active room |
| Typing | one event every 10 seconds per active sender (a user who sent in the last 30 seconds) |
| Heartbeat | every 30 seconds |
| Push | off |

Senders are drawn evenly from all users. The room mix splits the users, not the rooms, because
every user holds one room channel and sends at the same rate.

## Provisioning the reference setup

Two machines in the same region:

* **Server machine**, 4 vCPU and 8 GB. Run Narada and Postgres on it with Docker, for example
  with `server/compose.yaml`. Narada must be reachable from the load machine on its HTTP port.
* **Load machine**, a separate machine of at least 4 vCPU and 8 GB with Elixir 1.18 or newer
  and Erlang/OTP 27 or newer (`os_mon` included, which is the default).

Raise the open-file limit on both machines before the full-size scenarios (25,000 sockets need
more than the usual 1,024 descriptors):

```sh
ulimit -n 100000
```

For the server container, set `ulimits: nofile: 100000` in the compose file. A load machine that
reaches 25,000 connections to one address needs an ephemeral port range of at least 30,000
ports (`sysctl net.ipv4.ip_local_port_range` on Linux; the default 32768-60999 is enough).

### Server settings

| Variable | Value | Why |
|---|---|---|
| `NARADA_AUTH_MODE` | `hs256` | The harness mints user tokens, which needs hs256 |
| `NARADA_ADMIN_TOKEN_MINT` | `true` | Allows `POST /admin/v1/tokens` |
| `NARADA_ADMIN_API_KEYS` | `<id>:<sha256 of the key>` | The harness authenticates with the key in `BENCH_ADMIN_KEY` |
| `NARADA_RATE_LIMIT_SEND` | `10000` (the maximum) | The default of 40 sends per minute and user is below what the harness asks of one user |
| `NARADA_BENCH_METRICS` | `true` | Logs the `bench_metrics` lines that `server-stats.sh` collects |

Leave everything else at its default and write down what you changed next to the report. The
harness needs no storage and sends no attachments.

## Running a scenario

```sh
cd bench
mix deps.get
export BENCH_ADMIN_KEY=<the admin key>
mix bench.run --scenario S --url URL --report PATH [--users N] [--rate R] [--duration D] \
  [--server-stats PATH]
```

`--scenario`, `--url` and `--report` are required. Every other option defaults to the
full-size value in the table, and scales the scenario when you set it.

| Scenario | What it does | Full-size defaults |
|---|---|---|
| `connections` | Ramps up to `--users` connections, each joining inbox, presence and its room, then holds them. Sends nothing | 25,000 users, `--ramp 500` per second, `--duration 600` |
| `throughput` | Connects `--users` users, then holds `--rate` sends per second | 25,000 users, 1,000 sends per second, 600 seconds |
| `sync` | Creates one account in `--sync-rooms` rooms and runs its complete first sync `--sync-runs` times, one after the other | 1,000 rooms, 20 runs |
| `mixed` | `connections` and `throughput` together, plus one first sync of a `--sync-rooms` room account per `--sync-interval` seconds during the hold | the `throughput` defaults, 1,000 rooms, every 60 seconds |

The other options:

| Option | Meaning |
|---|---|
| `--users N` | Simulated users (at least 2). Ignored by `sync` |
| `--rate R` | Sends per second. Ignored by `connections` and `sync` |
| `--ramp C` | Connections per second while ramping up |
| `--duration D` | Seconds to hold after the ramp. Ignored by `sync` |
| `--sync-rooms N`, `--sync-runs N`, `--sync-interval S` | The first-sync part |
| `--server-stats PATH` | Merge the file written by `scripts/server-stats.sh` into the report |
| `--strict` | Exit non-zero on any error, undelivered message or lost connection |

A small run, to check a setup:

```sh
mix bench.run --scenario mixed --users 50 --rate 10 --duration 60 --sync-rooms 200 \
  --url http://localhost:4000 --report /tmp/bench-report.json --strict
```

The first sync scenario takes `--sync-rooms` rooms of two members each (the account and one of
a few shared peers), which is the 1,000 room account of the target, paged with the largest page
size the server allows (200).

### Server stats

Run `scripts/server-stats.sh` on the server machine, start it before the harness and stop it
(Ctrl-C) after the harness has finished. It samples `docker stats` for the Narada and Postgres
containers every 5 seconds and collects the `bench_metrics` lines the Narada container logged
since it started, then writes one JSON file:

```sh
bench/scripts/server-stats.sh --output server-stats.json \
  --narada narada-narada-1 --postgres narada-db-1
```

Copy the file to the load machine and pass it as `--server-stats`. The script takes
`--interval` (seconds between samples) and `--duration` (stop by itself) as well, and works with
any POSIX shell that has `docker`, `awk`, `sed`, `grep` and `paste`.

### In CI

The `bench` job of `.github/workflows/ci.yml` runs a small `mixed` run (50 users, 10 sends per
second, 60 seconds, a 200 room sync account) against the smoke stack. `server/compose.bench.yaml`
adds the server settings and a `bench` service:

```sh
cd server
docker compose -f compose.yaml -f compose.smoke.yaml -f compose.bench.yaml up -d narada
docker compose -f compose.yaml -f compose.smoke.yaml -f compose.bench.yaml run --rm bench
```

The job fails when the harness exits non-zero, when any error count is above zero or when any
message is undelivered. It checks the harness and the load path, not performance: a shared CI
runner cannot meet the targets.

## Reading the report

The report is one JSON file. Its fields:

| Field | Meaning |
|---|---|
| `scenario`, `options` | The scenario and the options it used (the defaults included) |
| `room_mix` | Rooms and users by kind, the group size range and the share of users in direct chats |
| `connections` | `started`, `ready` (joined all three topics), `failed`, `held` (still connected at the end of the hold), `peak` |
| `sends` | `attempted`, `succeeded` and `per_second` (successful sends over the hold) |
| `send_to_receive_ms` | `median`, `p95`, `p99`, `max`, the number of `samples` and of `messages` |
| `undelivered` | Messages some other member did not receive within 10 seconds |
| `first_sync_ms` | `median`, `slowest` and every duration of the first-sync runs |
| `errors` | Counts by code: the server's error codes, `http_<status>`, `transport_<reason>`, `join_<code>_<topic>`, `socket_closed`, `connect_timeout`, `send_skipped`, `sync_incomplete` |
| `client_events` | How many heartbeats, delivered receipts, read receipts and typing events the clients sent |
| `server` | With `--server-stats`: per container CPU and memory (`cpu_percent_max`, `cpu_percent_mean`, `rss_bytes_max`) and the `bench_metrics` summaries; `null` without it |
| `load_machine` | The load machine's CPU: `cpu_percent_max`, `cpu_percent_mean`, the number of one-second `samples` and the `limit_percent` (70) |
| `valid`, `invalid_reasons` | `false` when the load machine's CPU went above 70 %, or could not be measured |
| `phases_s` | Seconds spent in setup, ramp and hold |
| `started_at`, `finished_at` | UTC timestamps |

How the numbers are made:

* **Send to receive** is the time from just before the HTTP request to each other member's first
  arrival of the matching `message.created` event, matched by `client_message_id`. Each send gives
  one sample per other member, and percentiles are taken over all samples, with the nearest-rank
  method. A message that some member does not receive within 10 seconds counts once as
  undelivered, and the late arrival gives no sample.
* **Sends per second** counts successful sends over the hold, so a server that rejects sends
  lowers it and fills `errors`.
* **The server's `bench_metrics`** are summed per event (`message_send` is the send transaction,
  `ledger_dispatch` the time from an event's insert to its broadcast): the exact `count`, the
  count-weighted mean of the interval medians as `median_us`, and the worst interval p95 and
  p99, all in microseconds.
* **Server memory** is what `docker stats` reports for the container: its usage without page
  cache. It is the closest figure to the RSS target that `docker stats` gives.
* **Load machine CPU** is the whole machine's utilisation, sampled once a second from the start
  of the connection ramp, including the setup.

A run counts only if `valid` is true. Check `errors` and `undelivered` before you look at the
latency: a latency over a run with errors is a latency over the messages that worked.

## Tests

The pure parts (frames, percentiles, the validity rule, the room mix and option scaling) have
unit tests that need no server:

```sh
cd bench
mix test
```
