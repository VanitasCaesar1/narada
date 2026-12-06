defmodule Bench.Scenarios.Sync do
  @moduledoc """
  The complete first sync of one account in `--sync-rooms` rooms, `--sync-runs` times, one
  after the other. The target applies to the slowest run.
  """

  @behaviour Bench.Scenario

  alias Bench.{Sampler, Setup, Sync}
  alias Bench.Scenarios.Common

  @impl true
  def run(options, admin, run_id) do
    started = System.monotonic_time(:millisecond)
    Common.log("creating an account in #{options.sync_rooms} rooms")
    account = Setup.sync_account(admin, options.sync_rooms, run_id)
    setup_s = Common.seconds_since(started)

    Sampler.start_window()
    hold_started = System.monotonic_time(:millisecond)

    durations =
      for n <- 1..options.sync_runs do
        duration = Sync.run(options.url, account.token, account.rooms)
        Common.log("sync run #{n} of #{options.sync_runs}: #{format(duration)}")
        duration
      end

    hold_s = Common.seconds_since(hold_started)
    window = Sampler.stop_window()

    %{
      sync_ms: Enum.reject(durations, &is_nil/1),
      window: window,
      phases: %{setup_s: setup_s, ramp_s: 0.0, hold_s: hold_s}
    }
  end

  defp format(nil), do: "failed"
  defp format(ms), do: "#{Float.round(ms, 1)} ms"
end
