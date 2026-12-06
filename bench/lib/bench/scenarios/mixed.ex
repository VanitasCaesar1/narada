defmodule Bench.Scenarios.Mixed do
  @moduledoc """
  `Bench.Scenarios.Connections` and `Bench.Scenarios.Throughput` together, plus one first sync
  of an account in `--sync-rooms` rooms every `--sync-interval` seconds (60 by default) during
  the hold. The first sync starts with the hold.
  """

  @behaviour Bench.Scenario

  alias Bench.{Sampler, Sender, Setup, Sync}
  alias Bench.Scenarios.Common

  @impl true
  def run(options, admin, run_id) do
    {users, room_mix, setup_s} = Common.setup_users(options, admin, run_id)
    sync_started = System.monotonic_time(:millisecond)
    account = Setup.sync_account(admin, options.sync_rooms, run_id)
    setup_s = setup_s + Common.seconds_since(sync_started)

    Sampler.start_window()
    ramp = Common.ramp(users, options.url, options.ramp)
    Common.log("sending #{options.rate} messages per second for #{options.duration} seconds")
    hold_started = System.monotonic_time(:millisecond)

    sender =
      Task.async(fn -> Sender.run(users, options.url, options.rate, options.duration) end)

    durations = sync_loop(options, account, hold_started, 0, [])
    sent = Task.await(sender, :infinity)
    hold_s = Common.seconds_since(hold_started)
    Common.drain()
    %{connected: samples} = window = Sampler.stop_window()

    %{
      room_mix: room_mix,
      connections: Common.connections(ramp, samples),
      sends: Common.sends(sent),
      delivery: Common.delivery(),
      sync_ms: Enum.reject(durations, &is_nil/1),
      window: window,
      phases: %{setup_s: setup_s, ramp_s: ramp.ramp_s, hold_s: hold_s}
    }
  end

  # One sync per interval, the first at the start of the hold, while the hold lasts.
  defp sync_loop(options, account, hold_started, n, acc) do
    due = hold_started + n * options.sync_interval * 1000
    now = System.monotonic_time(:millisecond)

    if due >= hold_started + options.duration * 1000 and n > 0 do
      Enum.reverse(acc)
    else
      if due > now, do: Process.sleep(due - now)
      duration = Sync.run(options.url, account.token, account.rooms)

      Common.log(
        "sync run #{n + 1}: #{if duration, do: "#{Float.round(duration, 1)} ms", else: "failed"}"
      )

      sync_loop(options, account, hold_started, n + 1, [duration | acc])
    end
  end
end
