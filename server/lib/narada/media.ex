defmodule Narada.Media do
  @moduledoc "Attachment key prefix, retention and MIME/size validation for uploads."

  @max_bytes 25 * 1024 * 1024
  @allowed_mimes ~w(
    image/jpeg image/png image/webp image/gif
    application/pdf
    audio/mp4 audio/mpeg audio/aac audio/m4a audio/webm
    video/mp4
  )

  @prefix "attachments/"

  def key_prefix, do: @prefix

  def retention do
    if retention_days(), do: "expiring", else: "permanent"
  end

  def expires_at do
    case retention_days() do
      nil -> nil
      days -> DateTime.utc_now() |> DateTime.add(days, :day)
    end
  end

  @doc """
  The storage key of an upload: `<storage prefix>attachments/<room_id>/<session_id>`. It
  carries no client filename.
  """
  def build_key(room_id, session_id),
    do: storage_prefix() <> key_prefix() <> "#{room_id}/#{session_id}"

  defp storage_prefix,
    do: :narada |> Application.get_env(Narada.Storage, []) |> Keyword.get(:prefix) || ""

  defp retention_days, do: Application.get_env(:narada, :attachment_retention_days)

  def validate_upload(content_type, size_bytes) do
    cond do
      content_type not in @allowed_mimes -> {:error, :file_type_not_allowed}
      not is_integer(size_bytes) or size_bytes <= 0 -> {:error, :invalid_size}
      size_bytes > @max_bytes -> {:error, {:file_too_large, @max_bytes}}
      true -> :ok
    end
  end

  def allowed_mimes, do: @allowed_mimes
end
