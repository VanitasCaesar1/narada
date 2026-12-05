defmodule NaradaWeb.AuthConnTest do
  use NaradaWeb.ConnCase, async: true
  alias Narada.TestToken

  test "REST 401 without token", %{conn: conn} do
    conn = get(conn, "/api/inbox")
    assert json_response(conn, 401)
  end

  test "REST ok with token", %{conn: conn} do
    token = TestToken.sign(Ecto.UUID.generate())

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/api/inbox")

    assert %{"data" => _} = json_response(conn, 200)
  end

  test "REST 403 account_suspended for a suspended user", %{conn: conn} do
    user_id = Ecto.UUID.generate()
    token = TestToken.sign(user_id)
    {:ok, _} = Narada.Accounts.suspend(user_id)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/api/inbox")

    assert json_response(conn, 403) == %{
             "error" => %{"code" => 403, "message" => "account_suspended"}
           }
  end

  test "a suspended user can sign in again after unsuspend", %{conn: conn} do
    user_id = Ecto.UUID.generate()
    token = TestToken.sign(user_id)
    {:ok, _} = Narada.Accounts.suspend(user_id)
    {:ok, _} = Narada.Accounts.unsuspend(user_id)

    conn =
      conn
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/api/inbox")

    assert %{"data" => _} = json_response(conn, 200)
  end
end
