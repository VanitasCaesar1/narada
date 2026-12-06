defmodule NaradaWeb.AttachmentController do
  use NaradaWeb, :controller

  alias Narada.Attachments
  alias NaradaWeb.AttachmentJSON

  action_fallback NaradaWeb.FallbackController

  plug NaradaWeb.Plugs.RateLimit, [action: :upload] when action in [:allocate]

  def allocate(conn, %{"room_id" => room_id, "files" => files}) do
    case Attachments.allocate(room_id, conn.assigns.current_user_id, files) do
      {:ok, sessions} ->
        conn
        |> put_status(:created)
        |> put_view(json: AttachmentJSON)
        |> render(:allocate, allocations: sessions)

      {:error, _reason} = error ->
        error
    end
  end

  def allocate(_conn, _params), do: {:error, :invalid_file_count}

  def complete(conn, %{"upload_id" => upload_id}) do
    case Attachments.complete(upload_id, conn.assigns.current_user_id) do
      {:ok, session} ->
        conn |> put_view(json: AttachmentJSON) |> render(:complete, session: session)

      {:error, _reason} = error ->
        error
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
        |> put_view(json: AttachmentJSON)
        |> render(:index, attachments: attachments)

      {:error, _reason} = error ->
        error
    end
  end

  def download(conn, %{"attachment_id" => attachment_id}) do
    case Attachments.authorize_download(attachment_id, conn.assigns.current_user_id) do
      {:ok, download} ->
        conn |> put_view(json: AttachmentJSON) |> render(:link, download: download)

      {:error, _reason} = error ->
        error
    end
  end

  def delete(conn, %{"attachment_id" => attachment_id}) do
    case Attachments.delete_attachment(attachment_id, conn.assigns.current_user_id) do
      {:ok, %{deletion_state: "deletion_pending"} = result} ->
        conn
        |> put_status(:accepted)
        |> put_view(json: AttachmentJSON)
        |> render(:deleted, result: result)

      {:ok, result} ->
        conn |> put_view(json: AttachmentJSON) |> render(:deleted, result: result)

      {:error, _reason} = error ->
        error
    end
  end
end
