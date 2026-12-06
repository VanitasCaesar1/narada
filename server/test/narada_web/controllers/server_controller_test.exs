defmodule NaradaWeb.ServerControllerTest do
  @moduledoc "Not async: tests change application settings."
  use NaradaWeb.ConnCase, async: false

  alias Narada.{TestEnv, TestToken}
  alias NaradaWeb.UserSocket

  setup %{conn: conn} do
    conn = put_req_header(conn, "authorization", "Bearer #{TestToken.sign(Ecto.UUID.generate())}")
    %{conn: conn}
  end

  test "requires authentication" do
    conn = get(Phoenix.ConnTest.build_conn(), ~p"/api/v1/server")
    assert %{"error" => %{"code" => "unauthorized"}} = json_response(conn, 401)
  end

  test "reports the contract version and the default limits", %{conn: conn} do
    info = conn |> get(~p"/api/v1/server") |> assert_response(200, "ServerInfo")

    assert info["api_version"] == 1
    assert info["protocol_versions"] == [1]
    assert info["feature_level"] == 5
    assert info["server_version"] == to_string(Application.spec(:narada, :vsn))
    assert info["features"] == %{"attachments" => %{"enabled" => true}}

    assert info["limits"] == %{
             "upload_max_bytes" => 26_214_400,
             "upload_allowed_types" => Narada.Limits.default_upload_allowed_types(),
             "message_body_max" => 10_000,
             "message_custom_max_bytes" => 16_384,
             "http_body_max_bytes" => 1_000_000,
             "max_room_members" => 100,
             "presence_query_max_user_ids" => 80,
             "history_limit_max" => 100,
             "socket_max_frame_bytes" => 262_144,
             "socket_max_channels" => 100,
             "rate_limits" => %{
               "send" => 40,
               "reaction" => 60,
               "upload" => 20,
               "typing" => 60,
               "read" => 600,
               "write" => 120,
               "sync" => 120,
               "socket_ticket" => 30,
               "receipt" => 600,
               "presence" => 60
             }
           }
  end

  test "reflects operator settings", %{conn: conn} do
    TestEnv.put(:uploads, max_bytes: 104_857_600, allowed_types: ["*"])
    TestEnv.put(Narada.RateLimit, limits: %{send: 120, reaction: 0})

    info = conn |> get(~p"/api/v1/server") |> assert_response(200, "ServerInfo")

    assert info["limits"]["upload_max_bytes"] == 104_857_600
    assert info["limits"]["upload_allowed_types"] == ["*"]

    assert info["limits"]["rate_limits"] == %{
             "send" => 120,
             "reaction" => 0,
             "upload" => 20,
             "typing" => 60,
             "read" => 600,
             "write" => 120,
             "sync" => 120,
             "socket_ticket" => 30,
             "receipt" => 600,
             "presence" => 60
           }
  end

  test "features report storage off and nothing the server cannot do yet", %{conn: conn} do
    previous = Application.get_env(:narada, Narada.Storage)
    Application.put_env(:narada, Narada.Storage, adapter: nil, prefix: "")
    on_exit(fn -> Application.put_env(:narada, Narada.Storage, previous) end)

    info = conn |> get(~p"/api/v1/server") |> assert_response(200, "ServerInfo")

    assert info["features"] == %{"attachments" => %{"enabled" => false}}
    refute Map.has_key?(info["features"], "push")
    refute Map.has_key?(info["features"], "calls")
  end

  test "its socket limits equal the endpoint configuration", %{conn: conn} do
    limits =
      conn
      |> get(~p"/api/v1/server")
      |> assert_response(200, "ServerInfo")
      |> Map.fetch!("limits")

    assert [{"/socket", UserSocket, options}] = NaradaWeb.Endpoint.__sockets__()
    assert limits["socket_max_frame_bytes"] == options[:websocket][:max_frame_size]
    assert limits["socket_max_channels"] == UserSocket.max_channels_per_transport()
  end
end
