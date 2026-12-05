defmodule Narada.RateLimit do
  @moduledoc """
  Per-user rate limits for writes (sends, reactions, uploads, typing), shared by the socket and
  REST. Fixed one-minute windows counted with `:ets.update_counter/4` on a public table, so a
  check never queues behind a GenServer. The process only owns the table and sweeps old windows.
  """
  use GenServer

  @table __MODULE__
  @window_ms 60_000
  @limits %{send: 40, reaction: 60, upload: 20, typing: 60}

  @doc "The actions that have a limit."
  @spec actions() :: [atom()]
  def actions, do: Map.keys(@limits)

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc "`:ok`, or `{:error, :rate_limited}` once `user_id` has used this minute's allowance for `action`."
  @spec check(String.t(), atom()) :: :ok | {:error, :rate_limited}
  def check(user_id, action) when is_map_key(@limits, action) and is_binary(user_id) do
    window = div(System.monotonic_time(:millisecond), @window_ms)
    key = {action, user_id, window}

    try do
      if :ets.update_counter(@table, key, {2, 1}, {key, 0}) > Map.fetch!(@limits, action),
        do: {:error, :rate_limited},
        else: :ok
    rescue
      # Table not up (tests without the app): never block a write on the limiter itself.
      ArgumentError -> :ok
    end
  end

  def check(_user_id, _action), do: :ok

  @impl true
  def init(_opts) do
    :ets.new(@table, [:set, :public, :named_table, write_concurrency: true])
    schedule_sweep()
    {:ok, nil}
  end

  @impl true
  def handle_info(:sweep, state) do
    current = div(System.monotonic_time(:millisecond), @window_ms)
    :ets.select_delete(@table, [{{{:_, :_, :"$1"}, :_}, [{:<, :"$1", current}], [true]}])
    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep, do: Process.send_after(self(), :sweep, @window_ms)
end
