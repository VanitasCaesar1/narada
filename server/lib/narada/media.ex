defmodule Narada.Media do
  @moduledoc "Attachment key prefix, retention and MIME/size validation for uploads."

  alias Narada.Limits

  @content_type ~r/^[a-z0-9][a-z0-9!#$&^_.+-]{0,63}\/[a-z0-9][a-z0-9!#$&^_.+-]{0,63}$/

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

  @doc """
  Whether `value` is a plain `type/subtype` in lower case, with no wildcard and no parameters.
  """
  @spec valid_content_type?(term()) :: boolean()
  def valid_content_type?(value), do: is_binary(value) and Regex.match?(@content_type, value)

  @doc """
  Checks a declared upload against the configured limits: the content type (it must be
  well formed, and on the allowed list unless any type is allowed), then the size.
  """
  def validate_upload(content_type, size_bytes) do
    max = Limits.upload_max_bytes()

    cond do
      not type_allowed?(content_type) -> {:error, :file_type_not_allowed}
      not is_integer(size_bytes) or size_bytes <= 0 -> {:error, :invalid_size}
      size_bytes > max -> {:error, {:file_too_large, max}}
      true -> :ok
    end
  end

  defp type_allowed?(content_type) do
    valid_content_type?(content_type) and
      case Limits.upload_allowed_types() do
        ["*"] -> true
        allowed -> content_type in allowed
      end
  end
end
