defmodule NaradaWeb.AttachmentJSON do
  @moduledoc "The attachment shapes: `attachment`, an upload `allocation`, a `download` link and a `deletion` result."

  alias Narada.Attachments.Attachment
  alias Narada.Timestamp

  @type t :: %{
          id: String.t(),
          message_id: String.t() | nil,
          filename: String.t(),
          content_type: String.t(),
          size_bytes: integer(),
          checksum_sha256: String.t(),
          retention_policy: String.t()
        }

  @spec attachment(%Attachment{}) :: t()
  def attachment(%Attachment{} = attachment) do
    %{
      id: attachment.id,
      message_id: attachment.message_id,
      filename: attachment.filename,
      content_type: attachment.content_type,
      size_bytes: attachment.size_bytes,
      checksum_sha256: attachment.checksum_sha256,
      retention_policy: attachment.retention_policy
    }
  end

  @doc "An upload session as `Narada.Attachments.allocate/3` returns it."
  @spec allocation(map()) :: map()
  def allocation(%{id: id, expires_at: expires_at, upload: upload}) do
    %{id: id, expires_at: Timestamp.encode(expires_at), upload: upload_json(upload)}
  end

  @doc "A presigned download as `Narada.Attachments.authorize_download/2` returns it."
  @spec download(map()) :: map()
  def download(%{} = download) do
    %{download | expires_at: Timestamp.encode(download.expires_at)}
  end

  @doc "The result of an attachment deletion request."
  @spec deletion(map()) :: map()
  def deletion(%{} = result) do
    %{
      result
      | deletion_requested_at: Timestamp.encode(result.deletion_requested_at),
        deleted_at: Timestamp.encode(result.deleted_at)
    }
  end

  defp upload_json(%{expires_at: %DateTime{} = expires_at} = upload),
    do: %{upload | expires_at: Timestamp.encode(expires_at)}

  defp upload_json(upload), do: upload

  # `render/3` entry points. A response body is `{"data": <shape>}`.

  def index(%{attachments: attachments}), do: %{data: Enum.map(attachments, &attachment/1)}
  def allocate(%{allocations: allocations}), do: %{data: Enum.map(allocations, &allocation/1)}
  def complete(%{session: session}), do: %{data: %{id: session.id, state: session.state}}
  def link(%{download: download}), do: %{data: download(download)}
  def deleted(%{result: result}), do: %{data: deletion(result)}
end
