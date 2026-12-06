defmodule Bench.Metrics do
  @moduledoc """
  The shared measurements of a run, in ETS tables written by many processes at once:

    * error counts by code;
    * counters (`:started`, `:ready`, `:failed`, `:connected`, `:in_flight`, `:sends_ok`,
      `:sends_failed`);
    * the sends (`client_message_id`, time just before the request, the other members);
    * the first arrival of each `message.created` by receiver.

  Times are `System.monotonic_time(:microsecond)`, which all processes of the VM share.
  """

  use GenServer

  @errors :bench_errors
  @counters :bench_counters
  @sends :bench_sends
  @arrivals :bench_arrivals

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @impl true
  def init(nil) do
    opts = [:public, :named_table, write_concurrency: true]
    :ets.new(@errors, [:set | opts])
    :ets.new(@counters, [:set | opts])
    :ets.new(@sends, [:set | opts])
    :ets.new(@arrivals, [:set | opts])
    {:ok, nil}
  end

  @doc "Counts one error under `code`."
  @spec error(String.t()) :: :ok
  def error(code) when is_binary(code) do
    :ets.update_counter(@errors, code, 1, {code, 0})
    :ok
  end

  @doc "Error counts by code."
  @spec errors() :: %{String.t() => non_neg_integer()}
  def errors, do: @errors |> :ets.tab2list() |> Map.new()

  @doc "Adds `by` to a counter and returns its new value."
  @spec incr(atom(), integer()) :: integer()
  def incr(key, by \\ 1), do: :ets.update_counter(@counters, key, by, {key, 0})

  @doc "The value of a counter (0 when never touched)."
  @spec get(atom()) :: integer()
  def get(key) do
    case :ets.lookup(@counters, key) do
      [{^key, value}] -> value
      [] -> 0
    end
  end

  @doc "Sets the run's stop flag; clients then stop reporting closed sockets as errors."
  @spec stopping() :: :ok
  def stopping do
    :ets.insert(@counters, {:stopping, 1})
    :ok
  end

  @doc "True once `stopping/0` was called."
  @spec stopping?() :: boolean()
  def stopping?, do: get(:stopping) == 1

  @doc "Records a send just before its request."
  @spec record_send(String.t(), integer(), [String.t()]) :: :ok
  def record_send(client_message_id, sent_at_us, receivers) do
    :ets.insert(@sends, {client_message_id, sent_at_us, receivers})
    :ok
  end

  @doc "Records the first arrival of a message at a receiver; later arrivals are ignored."
  @spec record_arrival(String.t(), String.t(), integer()) :: :ok
  def record_arrival(client_message_id, receiver_id, at_us) do
    :ets.insert_new(@arrivals, {{client_message_id, receiver_id}, at_us})
    :ok
  end

  @doc "The first arrival time of `{client_message_id, receiver_id}`, or `nil`."
  @spec arrival_at({String.t(), String.t()}) :: integer() | nil
  def arrival_at(key) do
    case :ets.lookup(@arrivals, key) do
      [{^key, at}] -> at
      [] -> nil
    end
  end

  @doc "Every recorded send as `{client_message_id, sent_at_us, receivers}`."
  @spec sends() :: [{String.t(), integer(), [String.t()]}]
  def sends, do: :ets.tab2list(@sends)

  @doc "How many arrivals the recorded sends expect: one per receiver of each send."
  @spec expected_arrivals() :: non_neg_integer()
  def expected_arrivals do
    :ets.foldl(fn {_id, _at, receivers}, acc -> acc + length(receivers) end, 0, @sends)
  end

  @doc "How many arrivals were recorded."
  @spec arrival_count() :: non_neg_integer()
  def arrival_count, do: :ets.info(@arrivals, :size)
end
