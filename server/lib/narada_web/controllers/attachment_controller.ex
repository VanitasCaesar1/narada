defmodule NaradaWeb.AttachmentController do
  use NaradaWeb, :controller

  alias Narada.Attachments

  plug NaradaWeb.Plugs.RateLimit, [action: :upload] when action in [:allocate]

  def allocate(conn, %{"id" => room_id, "files" => files}) do
    case Attachments.allocate(room_id, conn.assigns.current_user_id, files) do
      {:ok, sessions} ->
        conn |> put_status(:created) |> json(%{data: Enum.map(sessions, &allocation_json/1)})

      {:error, reason} ->
        error(conn, reason)
    end
  end

  def allocate(conn, _params), do: error(conn, :invalid_file_count)

  def complete(conn, %{"id" => id}) do
    case Attachments.complete(id, conn.assigns.current_user_id) do
      {:ok, session} -> json(conn, %{data: %{id: session.id, state: session.state}})
      {:error, reason} -> error(conn, reason)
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

      {:error, reason} ->
        error(conn, reason)
    end
  end

  def download(conn, %{"id" => attachment_id}) do
    case Attachments.authorize_download(attachment_id, conn.assigns.current_user_id) do
      {:ok, download} -> json(conn, %{data: download})
      {:error, reason} -> error(conn, reason)
    end
  end

  def delete(conn, %{"id" => attachment_id}) do
    case Attachments.delete_attachment(attachment_id, conn.assigns.current_user_id) do
      {:ok, %{deletion_state: "deletion_pending"} = result} ->
        conn |> put_status(:accepted) |> json(%{data: result})

      {:ok, result} ->
        json(conn, %{data: result})

      {:error, reason} ->
        error(conn, reason)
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

  defp error(conn, reason) do
    {status, message} = error_status(reason)

    conn
    |> put_status(status)
    |> json(%{error: %{code: Plug.Conn.Status.code(status), message: message}})
  end

  @doc false
  # Every reason a client route can answer, as `{status, message}`. Unknown reasons are 422.
  def error_status(reason) do
    case reason do
      :not_found ->
        {:not_found, "not found"}

      :forbidden ->
        {:forbidden, "forbidden"}

      reason
      when reason in [:not_permitted, :expired, :send_blocked, :frozen, :managed, :too_old] ->
        {:forbidden, Atom.to_string(reason)}

      :too_large ->
        {:unprocessable_entity, "too large"}

      :unsupported_mime ->
        {:unprocessable_entity, "unsupported mime"}

      :invalid_size ->
        {:unprocessable_entity, "invalid size"}

      :invalid_checksum ->
        {:unprocessable_entity, "invalid checksum"}

      :verification_mismatch ->
        {:unprocessable_entity, "verification_mismatch"}

      reason when reason in [:upload_incomplete, :invalid_state] ->
        {:conflict, Atom.to_string(reason)}

      reason when reason in [:storage_unavailable, :storage_not_configured] ->
        {:service_unavailable, Atom.to_string(reason)}

      _ ->
        {:unprocessable_entity, "invalid"}
    end
  end
end
