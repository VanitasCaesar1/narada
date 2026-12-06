defmodule Bench.Scenarios.Connections do
  @moduledoc """
  Ramps up to `--users` connections at `--ramp` per second, each holding inbox, presence and
  its room, then holds them for `--duration` seconds. Nothing is sent.
  """

  @behaviour Bench.Scenario

  alias Bench.{Metrics, Sampler}
  alias Bench.Scenarios.Common

  @impl true
  def run(options, admin, run_id) do
    {users, room_mix, setup_s} = Common.setup_users(options, admin, run_id)

    Sampler.start_window()
    ramp = Common.ramp(users, options.url, options.ramp)
    Common.log("holding #{Metrics.get(:connected)} connections for #{options.duration} seconds")
    hold_started = System.monotonic_time(:millisecond)
    Process.sleep(options.duration * 1000)
    hold_s = Common.seconds_since(hold_started)
    %{connected: samples} = window = Sampler.stop_window()

    %{
      room_mix: room_mix,
      connections: Common.connections(ramp, samples),
      window: window,
      phases: %{setup_s: setup_s, ramp_s: ramp.ramp_s, hold_s: hold_s}
    }
  end
end
