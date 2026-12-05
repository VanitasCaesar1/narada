defmodule Narada.Attachments.CleanupWorker do
  use Oban.Worker,
    queue: :attachment_maintenance,
    max_attempts: 5,
    unique: [period: 300, fields: [:worker], states: :incomplete]

  @impl Oban.Worker
  def perform(%Oban.Job{}) do
    {abandoned, _} = Narada.Attachments.cleanup_abandoned()
    expired = Narada.Attachments.cleanup_expired()
    {:ok, %{abandoned: abandoned, expired: expired}}
  end
end
