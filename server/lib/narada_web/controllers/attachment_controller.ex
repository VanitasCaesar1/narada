defmodule NaradaWeb.AttachmentController do
  use NaradaWeb, :controller

  alias Narada.Attachments

  action_fallback NaradaWeb.FallbackController

  plug NaradaWeb.Plugs.RateLimit, [action: :upload] when action in [:allocate]

  def allocate(conn, %{"id" => room_id, "files" => files}) do
    case Attachments.allocate(room_id, conn.assigns.current_user_id, files) do
      {:ok, sessions} ->
        conn |> put_status(:created) |> json(%{data: Enum.map(sessions, &allocation_json/1)})

      {:error, _reason} = error ->
        error
    end
  end

  def allocate(_conn, _params), do: {:error, :invalid_file_count}

  def complete(conn, %{"id" => id}) do
    case Attachments.complete(id, conn.assigns.current_user_id) do
      {:ok, session} -> json(conn, %{data: %{id: session.id, state: session.state}})
      {:error, _reason} = error -> error
    end
  end

  def attach(conn, %{"message_id" => message_id} = params) do
    case Attachments.attach(
           message_id,
           conn.assigns.current_user_id,
           params["upload_session_ids"],
           params["operation_id"]
         ) do
      {:ok, attachments} ->
        conn
        |> put_status(:created)
        |> json(%{data: Enum.map(attachments, &attachment_json/1)})

      {:error, _reason} = error ->
        error
    end
  end

  def download(conn, %{"id" => attachment_id}) do
    case Attachments.authorize_download(attachment_id, conn.assigns.current_user_id) do
      {:ok, download} -> json(conn, %{data: download})
      {:error, _reason} = error -> error
    end
  end

  def delete(conn, %{"id" => attachment_id}) do
    case Attachments.delete_attachment(attachment_id, conn.assigns.current_user_id) do
      {:ok, %{deletion_state: "deletion_pending"} = result} ->
        conn |> put_status(:accepted) |> json(%{data: result})

      {:ok, result} ->
        json(conn, %{data: result})

      {:error, _reason} = error ->
        error
    end
  end

  defp allocation_json(allocation) do
    Map.take(allocation, [:id, :expires_at, :upload])
  end

  defp attachment_json(attachment) do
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
end
