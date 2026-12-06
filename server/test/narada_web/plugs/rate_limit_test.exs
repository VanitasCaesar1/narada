defmodule NaradaWeb.Plugs.RateLimitTest do
  use NaradaWeb.ConnCase, async: true

  alias Narada.RateLimit
  alias Narada.TestToken
  alias NaradaWeb.Plugs.RateLimit, as: RateLimitPlug

  defp exhaust(user_id, action) do
    limit = Narada.Limits.rate_limit(action)

    assert Enum.count(1..(limit + 1), fn _ -> RateLimit.check(user_id, action) == :ok end) ==
             limit
  end

  defp routed(user_id, controller, action) do
    Plug.Test.conn(:post, "/")
    |> Plug.Conn.assign(:current_user_id, user_id)
    |> Plug.Conn.put_private(:phoenix_controller, controller)
    |> Plug.Conn.put_private(:phoenix_action, action)
  end

  test "a limited request gets 429 with retry-after in the header and in details" do
    user_id = Ecto.UUID.generate()
    exhaust(user_id, :send)

    conn =
      user_id
      |> routed(NaradaWeb.RoomController, :send_message)
      |> RateLimitPlug.call(RateLimitPlug.init([]))

    assert conn.halted
    assert conn.status == 429
    [retry_after] = get_resp_header(conn, "retry-after")
    assert String.to_integer(retry_after) in 1..60

    assert Jason.decode!(conn.resp_body) == %{
             "error" => %{
               "code" => "rate_limited",
               "message" => "Too many requests.",
               "status" => 429,
               "details" => %{"retry_after" => String.to_integer(retry_after)}
             }
           }
  end

  test "a request without a caller passes through" do
    conn = RateLimitPlug.call(Plug.Test.conn(:post, "/"), [])
    refute conn.halted
  end

  test "a route without a class passes through" do
    user_id = Ecto.UUID.generate()
    conn = RateLimitPlug.call(routed(user_id, NaradaWeb.NoSuchController, :nope), [])
    refute conn.halted
  end

  describe "on the router" do
    setup %{conn: conn} do
      user_id = Ecto.UUID.generate()
      peer_id = Ecto.UUID.generate()

      room =
        room_fixture(%{kind: "direct"}, [
          %{user_id: user_id, role: "member"},
          %{user_id: peer_id, role: "member"}
        ])

      conn = put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")
      %{conn: conn, room: room, user_id: user_id}
    end

    test "send is limited and an edit does not count against it", ctx do
      %{conn: conn, room: room, user_id: user_id} = ctx
      exhaust(user_id, :send)
      message_id = Ecto.UUID.generate()

      sent =
        post(conn, "/api/v1/rooms/#{room.id}/messages", %{
          "body" => "x",
          "client_message_id" => Ecto.UUID.generate()
        })

      assert %{"error" => %{"code" => "rate_limited", "details" => %{"retry_after" => seconds}}} =
               json_response(sent, 429)

      assert get_resp_header(sent, "retry-after") == [Integer.to_string(seconds)]

      edited = patch(conn, "/api/v1/rooms/#{room.id}/messages/#{message_id}", %{"body" => "y"})
      refute edited.status == 429
    end

    test "each class has its own count", ctx do
      %{conn: conn, user_id: user_id} = ctx

      for {class, path, method} <- [
            {:read, "/api/v1/server", :get},
            {:sync, "/api/v1/sync", :get},
            {:socket_ticket, "/api/v1/socket-ticket", :post},
            {:write, "/api/v1/devices/current", :delete},
            {:receipt, "/api/v1/rooms/#{ctx.room.id}/read", :post}
          ] do
        exhaust(user_id, class)
        limited = dispatch(conn, @endpoint, method, path)
        assert json_response(limited, 429)["error"]["code"] == "rate_limited"
        assert [_] = get_resp_header(limited, "retry-after")
      end

      # Every other class still has its allowance.
      assert RateLimit.check(user_id, :presence) == :ok
      assert RateLimit.check(user_id, :typing) == :ok
    end

    test "a request over a limit never reaches the controller", ctx do
      %{conn: conn, user_id: user_id} = ctx
      exhaust(user_id, :read)
      limited = get(conn, "/api/v1/rooms/#{ctx.room.id}")
      assert limited.halted
      assert limited.status == 429
      refute Map.has_key?(limited.private, :phoenix_controller)
    end

    test "reaction and upload have their own limits", ctx do
      %{conn: conn, room: room, user_id: user_id} = ctx
      message_id = Ecto.UUID.generate()
      exhaust(user_id, :reaction)
      exhaust(user_id, :upload)

      reacted =
        put(conn, "/api/v1/rooms/#{room.id}/messages/#{message_id}/reaction", %{
          "emoji" => "👍",
          "present" => true,
          "operation_id" => Ecto.UUID.generate()
        })

      assert json_response(reacted, 429)["error"]["code"] == "rate_limited"

      uploaded = post(conn, "/api/v1/rooms/#{room.id}/uploads", %{"files" => []})
      assert json_response(uploaded, 429)["error"]["code"] == "rate_limited"
    end
  end
end
