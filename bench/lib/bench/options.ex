defmodule Bench.Options do
  @moduledoc """
  Parses the `mix bench.run` command line and applies the scenario defaults.

  The defaults are the full-size values of the load profile. Every numeric option scales its
  scenario down (or up); `--scenario`, `--url` and `--report` have no default.

  | Scenario | Defaults |
  |---|---|
  | `connections` | 25,000 users, ramp 500 connections per second, hold 600 seconds |
  | `throughput` | 25,000 users, ramp 500 per second, 1,000 sends per second for 600 seconds |
  | `sync` | an account in 1,000 rooms, synced 20 times |
  | `mixed` | `throughput` plus one sync of an account in 1,000 rooms per 60 seconds |

  `--rate` is sends per second (it is 0 in `connections`, which sends nothing); `--ramp` is the
  connection ramp in connections per second; `--duration` is the hold time in seconds after the
  ramp. `--sync-rooms`, `--sync-runs` and `--sync-interval` shape the sync part. `sync` ignores
  `--users`, `--rate` and `--duration`.
  """

  @scenarios ~w(connections throughput sync mixed)

  @defaults %{
    "connections" => %{users: 25_000, rate: 0, ramp: 500, duration: 600},
    "throughput" => %{users: 25_000, rate: 1_000, ramp: 500, duration: 600},
    "sync" => %{users: 0, rate: 0, ramp: 0, duration: 0, sync_rooms: 1_000, sync_runs: 20},
    "mixed" => %{
      users: 25_000,
      rate: 1_000,
      ramp: 500,
      duration: 600,
      sync_rooms: 1_000,
      sync_interval: 60
    }
  }

  @common %{sync_rooms: 1_000, sync_runs: 20, sync_interval: 60}

  @switches [
    scenario: :string,
    users: :integer,
    rate: :integer,
    duration: :integer,
    ramp: :integer,
    sync_rooms: :integer,
    sync_runs: :integer,
    sync_interval: :integer,
    url: :string,
    report: :string,
    server_stats: :string,
    strict: :boolean
  ]

  @numeric ~w(users rate duration ramp sync_rooms sync_runs sync_interval)a

  @type t :: %{
          scenario: String.t(),
          users: non_neg_integer(),
          rate: non_neg_integer(),
          ramp: non_neg_integer(),
          duration: non_neg_integer(),
          sync_rooms: pos_integer(),
          sync_runs: pos_integer(),
          sync_interval: pos_integer(),
          url: String.t(),
          report: String.t(),
          server_stats: String.t() | nil,
          strict: boolean()
        }

  @doc "The scenario names."
  @spec scenarios() :: [String.t()]
  def scenarios, do: @scenarios

  @doc "The full-size defaults of `scenario`."
  @spec defaults(String.t()) :: map()
  def defaults(scenario), do: Map.merge(@common, Map.fetch!(@defaults, scenario))

  @doc """
  Parses `argv`. Returns `{:ok, options}` or `{:error, message}`.
  """
  @spec parse([String.t()]) :: {:ok, t()} | {:error, String.t()}
  def parse(argv) do
    case OptionParser.parse(argv, strict: @switches) do
      {parsed, [], []} -> build(Map.new(parsed))
      {_parsed, [arg | _], _invalid} -> {:error, "unexpected argument: #{arg}"}
      {_parsed, _rest, [{name, _} | _]} -> {:error, "invalid option: #{name}"}
    end
  end

  defp build(given) do
    with {:ok, scenario} <- fetch_scenario(given),
         {:ok, url} <- fetch_required(given, :url),
         {:ok, report} <- fetch_required(given, :report),
         options = Map.merge(defaults(scenario), Map.take(given, @numeric)),
         options =
           Map.merge(options, %{
             scenario: scenario,
             url: String.trim_trailing(url, "/"),
             report: report,
             server_stats: Map.get(given, :server_stats),
             strict: Map.get(given, :strict, false)
           }),
         :ok <- validate(options) do
      {:ok, options}
    end
  end

  defp fetch_scenario(%{scenario: scenario}) when scenario in @scenarios, do: {:ok, scenario}

  defp fetch_scenario(%{scenario: scenario}),
    do:
      {:error,
       "unknown scenario #{inspect(scenario)}, expected one of #{Enum.join(@scenarios, ", ")}"}

  defp fetch_scenario(_), do: {:error, "--scenario is required"}

  defp fetch_required(given, key) do
    case Map.get(given, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, "--#{key} is required"}
    end
  end

  defp validate(options) do
    cond do
      not match?(
        %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host),
        URI.parse(options.url)
      ) ->
        {:error, "--url must be an http(s) URL"}

      options.scenario != "sync" and options.users < 2 ->
        {:error, "--users must be at least 2"}

      options.scenario != "sync" and options.ramp < 1 ->
        {:error, "--ramp must be at least 1"}

      options.scenario != "sync" and options.duration < 1 ->
        {:error, "--duration must be at least 1"}

      options.scenario in ["throughput", "mixed"] and options.rate < 1 ->
        {:error, "--rate must be at least 1"}

      options.sync_rooms < 1 or options.sync_runs < 1 or options.sync_interval < 1 ->
        {:error, "--sync-rooms, --sync-runs and --sync-interval must be at least 1"}

      true ->
        :ok
    end
  end
end
