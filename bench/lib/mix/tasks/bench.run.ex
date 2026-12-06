defmodule Mix.Tasks.Bench.Run do
  @shortdoc "Runs a load scenario against a Narada server"

  @moduledoc """
  Runs a load scenario against a running Narada server and writes a JSON report.

      BENCH_ADMIN_KEY=... mix bench.run --scenario S --users N --rate R --duration D \\
        --url URL --report PATH [--server-stats PATH]

  Required: `--scenario` (`connections`, `throughput`, `sync` or `mixed`), `--url` and
  `--report`, and the admin API key in `BENCH_ADMIN_KEY`. Every other option defaults to the
  full-size value of the scenario (see `Bench.Options`).

    * `--users N`: simulated users
    * `--rate R`: sends per second
    * `--duration D`: seconds to hold after the ramp
    * `--ramp C`: connections per second while ramping up
    * `--sync-rooms N`, `--sync-runs N`, `--sync-interval S`: the first-sync part
    * `--server-stats PATH`: the file written by `scripts/server-stats.sh`
    * `--strict`: exit non-zero on any error, undelivered message or lost connection
  """

  use Mix.Task

  @impl true
  def run(argv) do
    Mix.Task.run("app.start")

    options =
      case Bench.Options.parse(argv) do
        {:ok, options} -> options
        {:error, message} -> Mix.raise(message)
      end

    admin_key =
      case System.get_env("BENCH_ADMIN_KEY") do
        key when is_binary(key) and key != "" -> key
        _ -> Mix.raise("BENCH_ADMIN_KEY is not set")
      end

    {report, failures} =
      try do
        Bench.Run.run(options, admin_key)
      rescue
        error in RuntimeError -> Mix.raise(Exception.message(error))
      end

    print(report, options.report)

    if options.strict and failures != [] do
      Mix.raise("bench failed: " <> Enum.join(failures, "; "))
    end
  end

  defp print(report, path) do
    connections = report["connections"]
    sends = report["sends"]
    latency = report["send_to_receive_ms"]
    sync = report["first_sync_ms"]

    lines =
      [
        "scenario: #{report["scenario"]}",
        connections && "connections held: #{connections["held"]} of #{connections["started"]}",
        sends && "sends per second: #{sends["per_second"]}",
        latency && "send to receive (ms): " <> percentiles(latency),
        report["undelivered"] > 0 && "undelivered: #{report["undelivered"]}",
        sync && "first sync (ms): median #{sync["median"]}, slowest #{sync["slowest"]}",
        "errors: #{inspect(report["errors"])}",
        "valid: #{report["valid"]} #{inspect(report["invalid_reasons"])}",
        "report: #{path}"
      ]
      |> Enum.filter(& &1)

    Mix.shell().info(Enum.join(lines, "\n"))
  end

  defp percentiles(latency),
    do: "median #{latency["median"]}, p95 #{latency["p95"]}, p99 #{latency["p99"]}"
end
