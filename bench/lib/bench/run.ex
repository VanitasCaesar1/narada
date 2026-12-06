defmodule Bench.Run do
  @moduledoc """
  Runs one scenario end to end: setup, measurement, report. Used by `mix bench.run`.
  """

  alias Bench.{Api, Metrics, Options, Report, Scenario, Setup}

  @doc """
  Runs the scenario described by `options` and writes the report. Returns the report and the
  list of strict-mode failures (empty when the run was clean).
  """
  @spec run(Options.t(), String.t()) :: {map(), [String.t()]}
  def run(options, admin_key) do
    admin = Api.new(options.url, admin_key)
    run_id = Setup.run_id()
    started_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    result = Scenario.module(options.scenario).run(options, admin, run_id)
    Metrics.stopping()

    times = %{
      started_at: started_at,
      finished_at: DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()
    }

    report = Report.build(options, result, Report.read_server_stats(options.server_stats), times)
    Report.write(report, options.report)
    {report, failures(report)}
  end

  @doc """
  What `--strict` refuses: any error, any undelivered message, any failed sync (an error), and
  a connection that did not stay held.
  """
  @spec failures(map()) :: [String.t()]
  def failures(report) do
    errors = report["errors"] |> Map.values() |> Enum.sum()

    [
      {errors > 0, "#{errors} errors: #{inspect(report["errors"])}"},
      {report["undelivered"] > 0, "#{report["undelivered"]} undelivered messages"},
      {not held?(report["connections"]), "not every connection was held"}
    ]
    |> Enum.filter(&elem(&1, 0))
    |> Enum.map(&elem(&1, 1))
  end

  defp held?(nil), do: true
  defp held?(%{"held" => held, "started" => started}), do: held == started
end
