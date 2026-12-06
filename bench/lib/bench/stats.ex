defmodule Bench.Stats do
  @moduledoc """
  The pure math of the report: percentiles and the send-to-receive samples.

  Percentiles use the nearest-rank method, like the server's `bench_metrics` lines, so the two
  sides of a report are comparable. The median is the 50th percentile.
  """

  # A message some member does not receive within this time counts as undelivered.
  @delivery_window_us 10_000_000

  @doc "The delivery window in microseconds."
  @spec delivery_window_us() :: pos_integer()
  def delivery_window_us, do: @delivery_window_us

  @doc "Nearest-rank percentile of an ascending list. `nil` for an empty list."
  @spec percentile([number()], number()) :: number() | nil
  def percentile([], _p), do: nil

  def percentile(sorted, p) when p >= 0 and p <= 100 do
    size = length(sorted)
    Enum.at(sorted, max(ceil(size * p / 100) - 1, 0))
  end

  @doc "Median, p95, p99, max and count of a list (any order)."
  @spec summary([number()]) :: map()
  def summary(values) do
    sorted = Enum.sort(values)

    %{
      "count" => length(sorted),
      "median" => percentile(sorted, 50),
      "p95" => percentile(sorted, 95),
      "p99" => percentile(sorted, 99),
      "max" => List.last(sorted)
    }
  end

  @doc """
  Turns sends and arrivals into send-to-receive samples.

  `sends` is an enumerable of `{client_message_id, sent_at_us, receiver_ids}`, where
  `sent_at_us` is taken just before the HTTP request and `receiver_ids` are the other members
  of the room. `arrival_at` is a function from `{client_message_id, receiver_id}` to the first
  arrival time in microseconds, or `nil`.

  Each send gives one sample (in milliseconds) per receiver that got the message within the
  delivery window. A send some receiver did not get within the window counts as one undelivered
  message. Returns `%{samples: [ms], undelivered: n, messages: n}`.
  """
  @spec delivery(Enumerable.t(), ({String.t(), String.t()} -> integer() | nil)) :: map()
  def delivery(sends, arrival_at) do
    Enum.reduce(sends, %{samples: [], undelivered: 0, messages: 0}, fn
      {cmid, sent_at, receivers}, acc ->
        latencies =
          Enum.map(receivers, fn receiver ->
            case arrival_at.({cmid, receiver}) do
              nil -> nil
              arrived -> arrived - sent_at
            end
          end)

        on_time = Enum.filter(latencies, &(is_integer(&1) and &1 <= @delivery_window_us))
        complete? = length(on_time) == length(receivers)

        %{
          samples: Enum.map(on_time, &(&1 / 1000)) ++ acc.samples,
          undelivered: acc.undelivered + if(complete?, do: 0, else: 1),
          messages: acc.messages + 1
        }
    end)
  end
end
