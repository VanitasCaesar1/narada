defmodule Narada.BenchMetrics do
  @moduledoc """
  Summarises the send and dispatch timings for load runs. Started only when
  `NARADA_BENCH_METRICS=true`.

  It attaches to `[:narada, :message, :send, :stop]` and `[:narada, :ledger, :dispatch]`, keeps
  each interval's samples (at most `@max_samples` per event, the first ones) and logs one JSON
  line tagged `bench_metrics` per interval with count, median, p95 and p99 in microseconds. The
  count is exact; the percentiles come from the kept samples. Memory is bounded and each interval
  starts empty.
  """

  use GenServer

  require Logger

  @interval_ms 10_000
  @max_samples 100_000
  @handler_id "narada-bench-metrics"
  @events [
    {:message_send, [:narada, :message, :send, :stop]},
    {:ledger_dispatch, [:narada, :ledger, :dispatch]}
  ]

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    interval = Keyword.get(opts, :interval_ms, @interval_ms)
    :telemetry.detach(@handler_id)

    :ok =
      :telemetry.attach_many(
        @handler_id,
        Enum.map(@events, &elem(&1, 1)),
        &__MODULE__.handle_event/4,
        self()
      )

    Process.send_after(self(), :flush, interval)
    {:ok, %{interval: interval, window: empty_window()}}
  end

  @doc false
  def handle_event([:narada, :message, :send, :stop], %{duration: duration}, _meta, pid),
    do:
      send(
        pid,
        {:sample, :message_send, System.convert_time_unit(duration, :native, :microsecond)}
      )

  def handle_event([:narada, :ledger, :dispatch], %{insert_to_broadcast_us: us}, _meta, pid),
    do: send(pid, {:sample, :ledger_dispatch, us})

  @impl true
  def handle_info({:sample, key, value}, %{window: window} = state) do
    {count, samples} = Map.fetch!(window, key)
    samples = if count < @max_samples, do: [value | samples], else: samples
    {:noreply, %{state | window: Map.put(window, key, {count + 1, samples})}}
  end

  def handle_info(:flush, %{interval: interval, window: window} = state) do
    Logger.info(line(window, interval))
    Process.send_after(self(), :flush, interval)
    {:noreply, %{state | window: empty_window()}}
  end

  @impl true
  def terminate(_reason, _state), do: :telemetry.detach(@handler_id)

  defp empty_window, do: Map.new(@events, fn {key, _event} -> {key, {0, []}} end)

  defp line(window, interval) do
    summaries = Map.new(window, fn {key, {count, samples}} -> {key, summary(count, samples)} end)

    summaries
    |> Map.merge(%{tag: "bench_metrics", interval_ms: interval, unit: "us"})
    |> Jason.encode!()
  end

  defp summary(0, _samples), do: %{count: 0, median: nil, p95: nil, p99: nil}

  defp summary(count, samples) do
    sorted = Enum.sort(samples)
    size = length(sorted)

    %{
      count: count,
      median: percentile(sorted, size, 50),
      p95: percentile(sorted, size, 95),
      p99: percentile(sorted, size, 99)
    }
  end

  # Nearest rank.
  defp percentile(sorted, size, p), do: Enum.at(sorted, max(ceil(size * p / 100) - 1, 0))
end
