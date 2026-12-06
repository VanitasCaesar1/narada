defmodule NaradaWeb.Plugs.ForceSSLTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias NaradaWeb.Plugs.ForceSSL

  defp run(conn, enabled), do: ForceSSL.call(conn, ForceSSL.init(enabled: enabled))

  test "redirects plain HTTP to HTTPS when on" do
    conn = run(conn(:get, "/api/v1/inbox?x=1"), true)

    assert conn.halted
    assert conn.status == 301

    assert Plug.Conn.get_resp_header(conn, "location") == [
             "https://www.example.com/api/v1/inbox?x=1"
           ]
  end

  test "passes a request through and sets HSTS when it arrived over HTTPS via the proxy header" do
    conn =
      conn(:get, "/api/v1/inbox")
      |> Plug.Conn.put_req_header("x-forwarded-proto", "https")
      |> run(true)

    refute conn.halted
    assert [hsts] = Plug.Conn.get_resp_header(conn, "strict-transport-security")
    assert hsts =~ "max-age="
  end

  test "never redirects /health" do
    conn = run(conn(:get, "/health"), true)

    refute conn.halted
    assert conn.status == nil
  end

  test "passes plain HTTP through when off" do
    conn = run(conn(:get, "/api/v1/inbox"), false)

    refute conn.halted
    assert conn.status == nil
    assert Plug.Conn.get_resp_header(conn, "location") == []
  end
end
