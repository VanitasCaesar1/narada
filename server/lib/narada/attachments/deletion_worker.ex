defmodule Narada.Attachments.DeletionWorker do
  use Oban.Worker,
    queue: :attachment_maintenance,
    max_attempts: 10,
    unique: [
      period: :infinity,
      fields: [:args, :queue],
      keys: [:attachment_id],
      states: :incomplete
    ]

  require Logger

  alias Narada.{Attachments, Storage}

  @impl Oban.Worker
  def perform(%Oban.Job{args: %{"attachment_id" => attachment_id}} = job) do
    case Attachments.deletion_payload(attachment_id) do
      {:ok, :already_deleted} ->
        {:ok, :already_deleted}

      {:ok, attachment} ->
        case Storage.delete(attachment.storage_key) do
          :ok ->
            Attachments.confirm_deletion(attachment.id)

          {:error, :storage_not_configured} ->
            Logger.warning("Attachment deletion cancelled: storage is not configured",
              attachment_id: attachment.id
            )

            {:cancel, "storage_not_configured"}

          {:error, _reason} ->
            final? = job.attempt >= job.max_attempts
            record_failure(attachment.id, job, "storage_unavailable", final?)
            {:error, :storage_unavailable}
        end

      {:error, :attachment_not_found} ->
        {:cancel, "attachment_not_found"}

      {:error, :invalid_state} ->
        {:cancel, "attachment_invalid_state"}
    end
  end

  defp record_failure(attachment_id, job, code, final?) do
    :ok = Attachments.record_deletion_failure(attachment_id, job.attempt, code, final?)

    event = if final?, do: :dead_letter, else: :retry

    :telemetry.execute(
      [:narada, :attachments, :deletion, event],
      %{count: 1},
      %{attachment_id: attachment_id, attempt: job.attempt}
    )

    log = if final?, do: &Logger.error/2, else: &Logger.warning/2
    log.("Attachment deletion failed", attachment_id: attachment_id, attempt: job.attempt)
  end
end
