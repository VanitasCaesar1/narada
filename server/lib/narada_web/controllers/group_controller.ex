defmodule NaradaWeb.GroupController do
  use NaradaWeb, :controller
  alias Narada.Chat

  action_fallback NaradaWeb.FallbackController

  def remove_member(conn, %{"id" => id, "user_id" => target_user_id}) do
    actor_id = conn.assigns.current_user_id

    with {:ok, _} <- Chat.remove_member(id, actor_id, target_user_id) do
      json(conn, %{ok: true})
    end
  end
end
