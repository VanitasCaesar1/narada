defmodule NaradaWeb.Plugs.AdminAuthTest do
  use NaradaWeb.ConnCase, async: false

  import ExUnit.CaptureLog

  alias NaradaWeb.Plugs.AdminAuth

  @path "/admin/v1/users/someone/unsuspend"

  setup do
    original = Application.get_env(:narada, :admin)
    on_exit(fn -> Application.put_env(:narada, :admin, original) end)
    :ok
  end

  defp hash(key), do: Base.encode16(:crypto.hash(:sha256, key), case: :lower)

  defp call(conn, key) do
    conn = if key, do: put_req_header(conn, "authorization", "Bearer #{key}"), else: conn
    post(conn, @path)
  end

  defp assert_unauthorized(conn) do
    assert %{"error" => %{"code" => "unauthorized", "message" => message, "details" => %{}}} =
             json_response(conn, 401)

    assert is_binary(message)
  end

  test "a missing key and a wrong key are refused", %{conn: conn} do
    assert_unauthorized(call(conn, nil))
    assert_unauthorized(call(conn, "not-the-key"))
    assert_unauthorized(call(conn, ""))
  end

  test "the right key passes the plug", %{conn: conn} do
    # An unknown subject reaches the controller: 404 user_not_found, not 401.
    assert %{"error" => %{"code" => "user_not_found"}} =
             conn |> call("test-admin-key") |> json_response(404)
  end

  test "a key id removed from config is refused", %{conn: conn} do
    Application.put_env(:narada, :admin, keys: [{"old", hash("old-key")}], token_mint: false)

    assert %{"error" => %{"code" => "user_not_found"}} =
             conn |> call("old-key") |> json_response(404)

    Application.put_env(:narada, :admin, keys: [{"new", hash("new-key")}], token_mint: false)
    assert_unauthorized(call(conn, "old-key"))

    assert %{"error" => %{"code" => "user_not_found"}} =
             conn |> call("new-key") |> json_response(404)
  end

  test "every configured key works, and the key id is assigned and put into log metadata",
       %{conn: conn} do
    Application.put_env(:narada, :admin,
      keys: [{"first", hash("key-one")}, {"second", hash("key-two")}],
      token_mint: false
    )

    conn = call(conn, "key-two")
    assert conn.assigns.admin_key_id == "second"
    assert Logger.metadata()[:admin_key_id] == "second"
  end

  test "an unset key list gives 401 on every request and logs one warning", %{conn: conn} do
    Application.put_env(:narada, :admin, keys: [], token_mint: false)
    AdminAuth.reset_warning()

    log =
      capture_log(fn ->
        assert_unauthorized(call(conn, nil))
        assert_unauthorized(call(conn, "test-admin-key"))
        assert_unauthorized(call(conn, "another"))
      end)

    assert length(String.split(log, "NARADA_ADMIN_API_KEYS is not set")) == 2
  end
end
