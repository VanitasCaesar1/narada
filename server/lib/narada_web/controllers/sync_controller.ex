defmodule NaradaWeb.SyncController do
  use NaradaWeb, :controller

  alias NaradaWeb.{Params, SyncJSON}

  action_fallback NaradaWeb.FallbackController

  def show(conn, _params) do
    query = conn.query_params

    with {:ok, limit} <- Params.limit(query, 100, 200),
         {:ok, result} <-
           Narada.Sync.fetch(conn.assigns.current_user_id, query["cursor"], limit: limit) do
      conn |> put_view(json: SyncJSON) |> render(:show, result: result)
    end
  end
end
