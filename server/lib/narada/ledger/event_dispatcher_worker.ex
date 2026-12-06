defmodule Narada.Ledger.EventDispatcherWorker do
  use Oban.Worker,
    queue: :ledger_events,
    max_attempts: 20,
    unique: [
      period: 60,
      fields: [:args, :queue],
      keys: [:room_id],
      states: :incomplete
    ]

  alias Narada.Ledger.EventDispatcher

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"room_id" => room_id}}) do
    case EventDispatcher.dispatch(room_id) do
      {:ok, count} -> {:ok, %{dispatched: count}}
      {:error, :object_missing} -> {:cancel, "room not found"}
      {:error, reason} -> {:error, reason}
    end
  end
end
