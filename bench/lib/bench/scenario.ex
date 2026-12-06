defmodule Bench.Scenario do
  @moduledoc """
  A scenario runs against a prepared admin client and returns its raw measurements, which
  `Bench.Report` turns into the report.

  The result map has these keys (a scenario leaves out what it does not measure):

    * `:room_mix`: the recorded room mix;
    * `:connections`: `%{started, ready, failed, held, peak, ramp_s}`;
    * `:sends`: `%{attempted, ok, elapsed_s}`;
    * `:delivery`: `%{samples, undelivered, messages}` from `Bench.Stats.delivery/2`;
    * `:sync_ms`: the durations of the first-sync runs, in milliseconds;
    * `:phases`: seconds spent in `setup`, `ramp` and `hold`.
  """

  @callback run(Bench.Options.t(), Bench.Api.t(), String.t()) :: map()

  @doc "The scenario module for a scenario name."
  @spec module(String.t()) :: module()
  def module("connections"), do: Bench.Scenarios.Connections
  def module("throughput"), do: Bench.Scenarios.Throughput
  def module("sync"), do: Bench.Scenarios.Sync
  def module("mixed"), do: Bench.Scenarios.Mixed
end
