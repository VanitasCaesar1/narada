defmodule Narada.Sync.PruneWorker do
  use Oban.Worker,
    queue: :sync_maintenance,
    max_attempts: 5,
    unique: [period: 3_600, fields: [:worker], states: :incomplete]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {:ok, %{pruned: Narada.Sync.prune_expired()}}
  end
end
