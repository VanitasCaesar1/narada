defmodule NaradaWeb.GroupControllerTest do
  use NaradaWeb.ConnCase, async: true
  alias Narada.TestToken

  test "public group create cannot be enabled by client assertions", %{conn: conn} do
    token = TestToken.sign(Ecto.UUID.generate())

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("x-mutual-follow-ok", "true")
      |> post("/api/groups", %{
        "name" => "g",
        "member_ids" => [Ecto.UUID.generate()],
        "mutual_ok" => true
      })

    assert json_response(conn, 404)
  end

  test "public member-add cannot be enabled by client assertions", %{conn: conn} do
    token = TestToken.sign(Ecto.UUID.generate())

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> put_req_header("x-mutual-follow-ok", "true")
      |> post("/api/groups/#{Ecto.UUID.generate()}/members", %{
        "user_id" => Ecto.UUID.generate(),
        "mutual_ok" => true
      })

    assert json_response(conn, 404)
  end
end
