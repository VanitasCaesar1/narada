defmodule NaradaWeb.ServerController do
  use NaradaWeb, :controller

  alias NaradaWeb.ServerJSON

  def show(conn, _params) do
    conn |> put_view(json: ServerJSON) |> render(:show)
  end
end
