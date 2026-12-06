defmodule NaradaWeb.MemberController do
  use NaradaWeb, :controller

  alias Narada.Chat

  action_fallback NaradaWeb.FallbackController

  # The caller's own user id means leave.
  def delete(conn, %{"room_id" => room_id, "user_id" => target_user_id}) do
    with {:ok, _member} <-
           Chat.remove_member(room_id, conn.assigns.current_user_id, target_user_id) do
      send_resp(conn, :no_content, "")
    end
  end
end
