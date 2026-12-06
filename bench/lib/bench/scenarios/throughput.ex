defmodule Bench.Scenarios.Throughput do
  @moduledoc """
  Connects `--users` users, then holds `--rate` sends per second for `--duration` seconds while
  every client sends receipts and typing events at the load profile's rates.
  """

  @behaviour Bench.Scenario

  alias Bench.{Sampler, Sender}
  alias Bench.Scenarios.Common

  @impl true
  def run(options, admin, run_id) do
    {users, room_mix, setup_s} = Common.setup_users(options, admin, run_id)

    Sampler.start_window()
    ramp = Common.ramp(users, options.url, options.ramp)
    Common.log("sending #{options.rate} messages per second for #{options.duration} seconds")
    hold_started = System.monotonic_time(:millisecond)
    sent = Sender.run(users, options.url, options.rate, options.duration)
    hold_s = Common.seconds_since(hold_started)
    Common.drain()
    %{connected: samples} = window = Sampler.stop_window()

    %{
      room_mix: room_mix,
      connections: Common.connections(ramp, samples),
      sends: Common.sends(sent),
      delivery: Common.delivery(),
      window: window,
      phases: %{setup_s: setup_s, ramp_s: ramp.ramp_s, hold_s: hold_s}
    }
  end
end
