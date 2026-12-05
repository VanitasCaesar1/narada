defmodule Narada.Storage.DeleteObjectWorker do
  @moduledoc """
  Deletes the object of an abandoned upload. An abandoned session has no attachment row,
  so it cannot use `Narada.Attachments.DeletionWorker`.

  A 404 from the store counts as success. A storage error retries with Oban backoff, up
  to 20 attempts. With no storage configured the job cancels with a log line.
  """

  use Oban.Worker,
    queue: :attachment_maintenance,
    max_attempts: 20,
    unique: [period: :infinity, fields: [:args, :queue], keys: [:key], states: :incomplete]

  require Logger

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"key" => key}}) do
    case Narada.Storage.delete(key) do
      :ok ->
        :ok

      {:error, :storage_not_configured} ->
        Logger.warning("Object deletion cancelled: storage is not configured")
        {:cancel, "storage_not_configured"}

      {:error, _reason} ->
        {:error, :storage_unavailable}
    end
  end
end
