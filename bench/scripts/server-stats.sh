#!/bin/sh
# Samples the Narada and Postgres containers during a load run and collects the server's
# bench_metrics log lines. Run it on the server machine, start it before the harness and stop
# it (Ctrl-C) after the harness has finished. It writes one JSON file for `--server-stats`.
#
#   bench/scripts/server-stats.sh --output server-stats.json \
#     [--narada CONTAINER] [--postgres CONTAINER] [--interval SECONDS] [--duration SECONDS]
#
# Every INTERVAL seconds (5 by default) it reads `docker stats` for both containers: CPU in
# percent of one core, and memory in bytes (what docker reports as usage, the working set
# without page cache). When it stops, it reads the `bench_metrics` lines the Narada container
# logged since it started (the server needs NARADA_BENCH_METRICS=true). It needs docker and a
# POSIX shell with awk, sed, grep and paste. With --duration it stops by itself.
set -eu

narada=narada
postgres=postgres
interval=5
duration=
output=

usage() {
  sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//' >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --narada) narada=${2:?--narada needs a container name}; shift 2 ;;
    --postgres) postgres=${2:?--postgres needs a container name}; shift 2 ;;
    --interval) interval=${2:?--interval needs seconds}; shift 2 ;;
    --duration) duration=${2:?--duration needs seconds}; shift 2 ;;
    --output) output=${2:?--output needs a path}; shift 2 ;;
    -h | --help) usage ;;
    *) echo "unknown option: $1" >&2; usage ;;
  esac
done

[ -n "$output" ] || { echo "--output is required" >&2; usage; }
case "$interval" in
  '' | *[!0-9]* | 0) echo "--interval must be a positive integer" >&2; exit 2 ;;
esac
case "$duration" in
  *[!0-9]*) echo "--duration must be a positive integer" >&2; exit 2 ;;
esac

for container in "$narada" "$postgres"; do
  docker inspect --format '{{.Id}}' "$container" >/dev/null 2>&1 ||
    { echo "no such container: $container" >&2; exit 1; }
done

work=$(mktemp -d)
stop=0
cleanup() {
  rm -rf "$work"
}
trap cleanup EXIT
trap 'stop=1' INT TERM

now() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# One JSON object per sample: {"t", "cpu_percent", "mem_bytes"}. Reads docker's
# `{{.CPUPerc}} {{.MemUsage}}` for one container, for example `12.34% 1.5GiB / 7.7GiB`.
sample() {
  container=$1
  file=$2
  stamp=$(now)
  docker stats --no-stream --format '{{.CPUPerc}} {{.MemUsage}}' "$container" 2>/dev/null |
    awk -v t="$stamp" '
      function bytes(text,   n, unit) {
        n = text + 0
        unit = text
        sub(/^[0-9.]+/, "", unit)
        if (unit == "B") return n
        if (unit == "kB" || unit == "KB") return n * 1000
        if (unit == "KiB") return n * 1024
        if (unit == "MB") return n * 1000 * 1000
        if (unit == "MiB") return n * 1024 * 1024
        if (unit == "GB") return n * 1000 * 1000 * 1000
        if (unit == "GiB") return n * 1024 * 1024 * 1024
        return -1
      }
      NF >= 2 && $1 ~ /%$/ {
        cpu = $1
        sub(/%$/, "", cpu)
        mem = bytes($2)
        if (mem >= 0)
          printf "{\"t\":\"%s\",\"cpu_percent\":%.2f,\"mem_bytes\":%.0f}\n", t, cpu, mem
      }' >>"$file" || true
}

started=$(now)
started_s=$(date +%s)
echo "sampling $narada and $postgres every ${interval}s; Ctrl-C to stop and write $output" >&2

while [ "$stop" -eq 0 ]; do
  sample "$narada" "$work/narada.jsonl"
  sample "$postgres" "$work/postgres.jsonl"
  if [ -n "$duration" ] && [ $(($(date +%s) - started_s)) -ge "$duration" ]; then
    break
  fi
  [ "$stop" -eq 0 ] || break
  sleep "$interval" &
  wait $! || true
done

finished=$(now)

# The bench_metrics lines are JSON after the logger's prefix, one per 10 s interval.
docker logs --since "$started" "$narada" 2>&1 |
  grep '"tag":"bench_metrics"' |
  sed 's/^[^{]*//' >"$work/bench_metrics.jsonl" || true

join() {
  if [ -s "$1" ]; then paste -sd, - <"$1"; fi
}

touch "$work/narada.jsonl" "$work/postgres.jsonl" "$work/bench_metrics.jsonl"
tmp="$output.tmp.$$"
{
  printf '{"started_at":"%s","finished_at":"%s",' "$started" "$finished"
  printf '"interval_s":%s,' "$interval"
  printf '"containers":{"narada":[%s],"postgres":[%s]},' \
    "$(join "$work/narada.jsonl")" "$(join "$work/postgres.jsonl")"
  printf '"bench_metrics":[%s]}\n' "$(join "$work/bench_metrics.jsonl")"
} >"$tmp"
mv "$tmp" "$output"
echo "wrote $output" >&2
