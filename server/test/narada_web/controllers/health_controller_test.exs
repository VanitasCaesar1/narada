defmodule NaradaWeb.HealthControllerTest do
  use NaradaWeb.ConnCase, async: true

  test "GET /health returns ok", %{conn: conn} do
    conn = get(conn, "/health")

    assert %{"ok" => true} = json_response(conn, 200)
  end
end
