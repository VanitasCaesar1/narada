defmodule NaradaWeb.CORSTest do
  use NaradaWeb.ConnCase, async: false

  @allowed "https://app.example.com"

  setup do
    original = Application.get_env(:narada, :allowed_origins)
    Application.put_env(:narada, :allowed_origins, [@allowed])

    on_exit(fn ->
      if original == nil,
        do: Application.delete_env(:narada, :allowed_origins),
        else: Application.put_env(:narada, :allowed_origins, original)
    end)

    :ok
  end

  defp origin(conn, value), do: put_req_header(conn, "origin", value)

  test "an allowed origin gets CORS headers and no credentials or internal header", %{conn: conn} do
    conn = conn |> origin(@allowed) |> get("/api/v1/nope")

    assert get_resp_header(conn, "access-control-allow-origin") == [@allowed]
    assert get_resp_header(conn, "access-control-allow-credentials") == []
    assert get_resp_header(conn, "vary") |> Enum.join(",") =~ "origin"
    [headers] = get_resp_header(conn, "access-control-allow-headers")
    refute headers =~ "internal"

    assert get_resp_header(conn, "access-control-expose-headers") ==
             ["retry-after, x-request-id"]
  end

  test "a disallowed origin gets no CORS headers", %{conn: conn} do
    conn = conn |> origin("https://evil.example.com") |> get("/api/v1/nope")

    assert get_resp_header(conn, "access-control-allow-origin") == []
    assert get_resp_header(conn, "access-control-allow-credentials") == []
  end

  test "a preflight from an allowed origin returns 204 with max-age", %{conn: conn} do
    conn = conn |> origin(@allowed) |> options("/api/v1/messages")

    assert conn.status == 204
    assert get_resp_header(conn, "access-control-allow-origin") == [@allowed]
    assert get_resp_header(conn, "access-control-max-age") == ["600"]
    assert get_resp_header(conn, "access-control-allow-credentials") == []
    assert get_resp_header(conn, "access-control-expose-headers") == ["retry-after, x-request-id"]
  end

  test "a preflight from a disallowed origin is not answered with 204", %{conn: conn} do
    conn = conn |> origin("https://evil.example.com") |> options("/api/v1/messages")

    assert conn.status == 403
    assert get_resp_header(conn, "access-control-allow-origin") == []
    assert get_resp_header(conn, "access-control-max-age") == []
  end

  test "admin paths get no CORS, even for an allowed origin", %{conn: conn} do
    conn = conn |> origin(@allowed) |> post("/admin/v1/users/someone/unsuspend")
    assert get_resp_header(conn, "access-control-allow-origin") == []

    conn = build_conn() |> origin(@allowed) |> options("/admin/v1/users/someone/unsuspend")
    assert get_resp_header(conn, "access-control-allow-origin") == []
    assert get_resp_header(conn, "access-control-max-age") == []
    refute conn.status == 204
  end

  test "a double-slash admin path gets no CORS either" do
    conn =
      Plug.Test.conn(:options, "/admin/v1/users/someone/unsuspend")
      |> Map.put(:request_path, "//admin/v1/users/someone/unsuspend")
      |> origin(@allowed)
      |> NaradaWeb.CORS.call([])

    assert conn.path_info == ["admin", "v1", "users", "someone", "unsuspend"]
    assert get_resp_header(conn, "access-control-allow-origin") == []
    refute conn.halted
  end
end
