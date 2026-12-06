defmodule Bench.Scenarios.Common do
  @moduledoc """
  The steps the scenarios share: setting users up, ramping connections, and collecting what
  the clients and the sender recorded.
  """

  alias Bench.{Client, Metrics, Setup, Stats}

  @ramp_wait_ms 60_000

  @doc "Prints a progress line to stderr."
  @spec log(String.t()) :: :ok
  def log(message), do: IO.puts(:stderr, "[bench] " <> message)

  @doc "Seconds elapsed since `started` (a monotonic millisecond time)."
  @spec seconds_since(integer()) :: float()
  def seconds_since(started), do: (System.monotonic_time(:millisecond) - started) / 1000

  @doc "Creates the users and their rooms. Returns `{users, room_mix, seconds}`."
  @spec setup_users(Bench.Options.t(), Bench.Api.t(), String.t()) ::
          {[Setup.user()], map(), float()}
  def setup_users(options, admin, run_id) do
    started = System.monotonic_time(:millisecond)
    log("creating #{options.users} users and their rooms")
    {users, room_mix} = Setup.users(admin, options.users, run_id)
    {users, room_mix, seconds_since(started)}
  end

  @doc """
  Starts one client per user at `ramp` connections per second, then waits until every client
  is either connected or failed. Returns the connection counts so far.
  """
  @spec ramp([Setup.user()], String.t(), pos_integer()) :: map()
  def ramp(users, url, ramp) do
    log("ramping #{length(users)} connections at #{ramp} per second")
    started = System.monotonic_time(:microsecond)
    order = List.to_tuple(users)
    total = tuple_size(order)

    start_clients(order, total, url, ramp, started, 0)
    wait_for_clients(total)

    %{
      started: Metrics.get(:started),
      ready: Metrics.get(:ready),
      failed: Metrics.get(:failed),
      ramp_s: (System.monotonic_time(:microsecond) - started) / 1.0e6
    }
  end

  defp start_clients(_order, total, _url, _ramp, _started, total), do: :ok

  defp start_clients(order, total, url, ramp, started, count) do
    due =
      min(total, trunc((System.monotonic_time(:microsecond) - started) * ramp / 1_000_000) + 1)

    for n <- count..(due - 1)//1, do: Client.start(elem(order, n), url)

    if due < total, do: Process.sleep(10)
    start_clients(order, total, url, ramp, started, due)
  end

  defp wait_for_clients(total) do
    deadline = System.monotonic_time(:millisecond) + @ramp_wait_ms

    Stream.repeatedly(fn ->
      Process.sleep(100)
      Metrics.get(:ready) + Metrics.get(:failed)
    end)
    |> Enum.find(&(&1 >= total or System.monotonic_time(:millisecond) > deadline))
  end

  @doc "The connection counts at the end of the hold, merged with the ramp's."
  @spec connections(map(), [non_neg_integer()]) :: map()
  def connections(ramp, samples) do
    held = Metrics.get(:connected)
    Map.merge(ramp, %{held: held, peak: Enum.max([held | samples])})
  end

  @doc "Send-to-receive samples and undelivered messages of everything sent so far."
  @spec delivery() :: map()
  def delivery, do: Stats.delivery(Metrics.sends(), &Metrics.arrival_at/1)

  @doc "The sends' counts, from the sender's summary."
  @spec sends(map()) :: map()
  def sends(%{attempted: attempted, elapsed_s: elapsed_s}),
    do: %{attempted: attempted, ok: Metrics.get(:sends_ok), elapsed_s: elapsed_s}

  @doc """
  Waits until every message has arrived at every receiver, or the delivery window of
  `Bench.Stats` is over, whichever comes first.
  """
  @spec drain() :: :ok
  def drain do
    deadline = System.monotonic_time(:millisecond) + div(Stats.delivery_window_us(), 1000)
    expected = Metrics.expected_arrivals()

    Stream.repeatedly(fn ->
      Process.sleep(250)
      Metrics.arrival_count()
    end)
    |> Enum.find(&(&1 >= expected or System.monotonic_time(:millisecond) > deadline))

    :ok
  end
end
