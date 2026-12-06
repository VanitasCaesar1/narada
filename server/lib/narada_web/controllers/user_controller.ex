defmodule NaradaWeb.UserController do
  use NaradaWeb, :controller

  alias Narada.Chat
  alias NaradaWeb.{Params, UserJSON}

  action_fallback NaradaWeb.FallbackController

  @max_ids 100

  def index(conn, _params) do
    with {:ok, ids} <-
           Params.fetch(conn.query_params, "ids", {:uuid_list, @max_ids},
             required: true,
             source: :query,
             reason: :invalid_user_ids
           ) do
      users = Chat.list_related_users(conn.assigns.current_user_id, ids)
      conn |> put_view(json: UserJSON) |> render(:index, users: users)
    end
  end
end
