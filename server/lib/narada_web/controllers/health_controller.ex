defmodule NaradaWeb.HealthController do
  use NaradaWeb, :controller

  def show(conn, _params) do
    json(conn, %{ok: true})
  end
end
