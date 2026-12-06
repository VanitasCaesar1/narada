defmodule Bench.Report do
  @moduledoc """
  Builds the JSON report from a run's measurements and the server's stats file, and writes it.

  A report holds the scenario options and room mix, the connections held, sends per second,
  send-to-receive latency (median, p95, p99 and the undelivered count), first-sync durations,
  error counts by code, the server's CPU, RSS and `bench_metrics` summaries (from
  `scripts/server-stats.sh`, given as `--server-stats`), the load machine's CPU and `valid`.

  `valid` is false when the load machine's CPU went above 70 % (or could not be measured):
  a run on a saturated load generator measures the generator.
  """

  alias Bench.Stats

  @cpu_limit 70.0

  @doc "The load machine CPU limit in percent."
  @spec cpu_limit() :: float()
  def cpu_limit, do: @cpu_limit

  @doc """
  The validity of a run and why it is invalid, from the load machine's CPU samples (percent).
  """
  @spec validity([number()]) :: {boolean(), [String.t()]}
  def validity([]), do: {false, ["load machine CPU was not measured"]}

  def validity(cpu) do
    case Enum.max(cpu) do
      max when max > @cpu_limit ->
        {false,
         ["load machine CPU reached #{Float.round(max / 1, 1)} % (limit #{trunc(@cpu_limit)} %)"]}

      _ ->
        {true, []}
    end
  end

  @doc """
  Builds the report map. `result` is the scenario's result (see `Bench.Scenario`),
  `server` is the parsed server stats or `nil`.
  """
  @spec build(Bench.Options.t(), map(), map() | nil, %{
          started_at: String.t(),
          finished_at: String.t()
        }) ::
          map()
  def build(options, result, server, times) do
    window = Map.get(result, :window, %{cpu: [], connected: []})
    {valid, reasons} = validity(window.cpu)
    delivery = Map.get(result, :delivery)
    sync = Map.get(result, :sync_ms)

    %{
      "scenario" => options.scenario,
      "options" => options_map(options),
      "started_at" => times.started_at,
      "finished_at" => times.finished_at,
      "phases_s" => stringify(Map.get(result, :phases, %{})),
      "room_mix" => Map.get(result, :room_mix),
      "connections" => stringify(Map.get(result, :connections)),
      "sends" => sends(Map.get(result, :sends)),
      "send_to_receive_ms" => latency(delivery),
      "undelivered" => if(delivery, do: delivery.undelivered, else: 0),
      "first_sync_ms" => first_sync(sync),
      "client_events" => client_events(),
      "errors" => Bench.Metrics.errors(),
      "server" => server_section(server),
      "load_machine" => load_machine(window.cpu),
      "valid" => valid,
      "invalid_reasons" => reasons
    }
  end

  # The events the clients sent, from the counters of `Bench.Client`.
  defp client_events do
    for kind <- ~w(heartbeat delivered read typing)a, into: %{} do
      {Atom.to_string(kind), Bench.Metrics.get(Bench.Client.counter(kind))}
    end
  end

  # Only the options the scenario uses.
  defp options_map(%{scenario: scenario} = options) do
    keys =
      case scenario do
        "connections" -> [:users, :ramp, :duration]
        "throughput" -> [:users, :rate, :ramp, :duration]
        "sync" -> [:sync_rooms, :sync_runs]
        "mixed" -> [:users, :rate, :ramp, :duration, :sync_rooms, :sync_interval]
      end

    options |> Map.take([:scenario | keys]) |> stringify()
  end

  defp sends(nil), do: nil

  defp sends(%{attempted: attempted, ok: ok, elapsed_s: elapsed_s}) do
    %{
      "attempted" => attempted,
      "succeeded" => ok,
      "per_second" => if(elapsed_s > 0, do: Float.round(ok / elapsed_s, 2), else: 0.0)
    }
  end

  defp latency(nil), do: nil

  defp latency(%{samples: samples, messages: messages}) do
    %{"count" => count} = summary = Stats.summary(samples)
    Map.merge(summary, %{"messages" => messages, "samples" => count}) |> Map.delete("count")
  end

  defp first_sync(nil), do: nil

  defp first_sync(durations) do
    sorted = Enum.sort(durations)

    %{
      "runs" => length(sorted),
      "median" => Stats.percentile(sorted, 50),
      "slowest" => List.last(sorted),
      "durations" => durations
    }
  end

  defp load_machine(cpu) do
    %{
      "cpu_percent_max" => if(cpu == [], do: nil, else: Float.round(Enum.max(cpu) / 1, 2)),
      "cpu_percent_mean" => mean(cpu),
      "samples" => length(cpu),
      "limit_percent" => trunc(@cpu_limit)
    }
  end

  defp mean([]), do: nil
  defp mean(values), do: Float.round(Enum.sum(values) / length(values), 2)

  @doc """
  The server section of the report from the stats file written by `scripts/server-stats.sh`.
  `nil` stays `nil`.
  """
  @spec server_section(map() | nil) :: map() | nil
  def server_section(nil), do: nil

  def server_section(stats) do
    %{
      "containers" =>
        stats
        |> Map.get("containers", %{})
        |> Map.new(fn {role, samples} -> {role, container(samples)} end),
      "bench_metrics" => bench_metrics(Map.get(stats, "bench_metrics", []))
    }
  end

  defp container(samples) do
    cpu = for %{"cpu_percent" => value} <- samples, is_number(value), do: value
    mem = for %{"mem_bytes" => value} <- samples, is_number(value), do: value

    %{
      "samples" => length(samples),
      "cpu_percent_max" => if(cpu == [], do: nil, else: Enum.max(cpu)),
      "cpu_percent_mean" => mean(cpu),
      "rss_bytes_max" => if(mem == [], do: nil, else: Enum.max(mem))
    }
  end

  # One entry per event: the exact total count, the count-weighted mean of the interval medians
  # and the worst interval p95 and p99, all in microseconds.
  defp bench_metrics(lines) do
    for event <- ~w(message_send ledger_dispatch), into: %{} do
      intervals =
        for %{^event => %{"count" => count} = summary} <- lines, count > 0, do: summary

      {event, event_summary(intervals)}
    end
  end

  defp event_summary([]),
    do: %{
      "count" => 0,
      "intervals" => 0,
      "median_us" => nil,
      "p95_us_max" => nil,
      "p99_us_max" => nil
    }

  defp event_summary(intervals) do
    count = intervals |> Enum.map(& &1["count"]) |> Enum.sum()
    weighted = intervals |> Enum.map(&(&1["count"] * &1["median"])) |> Enum.sum()

    %{
      "count" => count,
      "intervals" => length(intervals),
      "median_us" => Float.round(weighted / count, 1),
      "p95_us_max" => intervals |> Enum.map(& &1["p95"]) |> Enum.max(),
      "p99_us_max" => intervals |> Enum.map(& &1["p99"]) |> Enum.max()
    }
  end

  @doc "Reads and parses the server stats file."
  @spec read_server_stats(String.t() | nil) :: map() | nil
  def read_server_stats(nil), do: nil

  def read_server_stats(path) do
    path |> File.read!() |> Jason.decode!()
  end

  @doc "Writes the report as pretty JSON, creating the directory."
  @spec write(map(), String.t()) :: :ok
  def write(report, path) do
    path |> Path.dirname() |> File.mkdir_p!()
    File.write!(path, Jason.encode!(report, pretty: true) <> "\n")
  end

  defp stringify(nil), do: nil
  defp stringify(map), do: Map.new(map, fn {key, value} -> {to_string(key), value} end)
end
