defmodule Bench.Sampler do
  @moduledoc """
  Samples the load machine once a second while a run is active: CPU utilisation from
  `:cpu_sup` (all schedulers of the machine, in percent) and the number of connected clients.

  A run counts only if the load machine stayed at or below 70 % CPU (`Bench.Report`).
  """

  use GenServer

  @interval_ms 1_000

  def start_link(_opts), do: GenServer.start_link(__MODULE__, nil, name: __MODULE__)

  @doc "Starts a sampling window, discarding earlier samples."
  @spec start_window() :: :ok
  def start_window, do: GenServer.call(__MODULE__, :start_window)

  @doc "Ends the window and returns `%{cpu: [percent], connected: [count]}`."
  @spec stop_window() :: %{cpu: [float()], connected: [non_neg_integer()]}
  def stop_window, do: GenServer.call(__MODULE__, :stop_window)

  @impl true
  def init(nil), do: {:ok, %{active: false, cpu: [], connected: []}}

  @impl true
  def handle_call(:start_window, _from, _state) do
    # The first reading covers the time since the last call and is meaningless.
    _ = cpu()
    schedule()
    {:reply, :ok, %{active: true, cpu: [], connected: []}}
  end

  def handle_call(:stop_window, _from, state) do
    # A last reading, so a window shorter than a second still has one sample.
    state = take_sample(state)

    {:reply, %{cpu: Enum.reverse(state.cpu), connected: Enum.reverse(state.connected)},
     %{state | active: false}}
  end

  @impl true
  def handle_info(:sample, %{active: true} = state) do
    schedule()
    {:noreply, take_sample(state)}
  end

  def handle_info(:sample, state), do: {:noreply, state}

  defp take_sample(state) do
    cpu =
      case cpu() do
        value when is_number(value) -> [value / 1 | state.cpu]
        _ -> state.cpu
      end

    %{state | cpu: cpu, connected: [Bench.Metrics.get(:connected) | state.connected]}
  end

  defp schedule, do: Process.send_after(self(), :sample, @interval_ms)

  defp cpu do
    :cpu_sup.util()
  catch
    _, _ -> nil
  end
end
