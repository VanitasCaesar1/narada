defmodule NaradaWeb.Plugs.RateLimitTest do
  use NaradaWeb.ConnCase, async: true

  alias Narada.RateLimit
  alias Narada.TestToken
  alias NaradaWeb.Plugs.RateLimit, as: RateLimitPlug

  defp exhaust(user_id, action) do
    limit = Enum.count(1..100, fn _ -> RateLimit.check(user_id, action) == :ok end)
    assert limit in [20, 40, 60]
  end

  test "init rejects an action without a limit" do
    assert_raise ArgumentError, fn -> RateLimitPlug.init(action: :nope) end
    assert RateLimitPlug.init(action: :send) == :send
  end

  test "a limited request gets 429 with retry-after in the header and in details" do
    user_id = Ecto.UUID.generate()
    exhaust(user_id, :send)

    conn =
      Plug.Test.conn(:post, "/")
      |> Plug.Conn.assign(:current_user_id, user_id)
      |> RateLimitPlug.call(:send)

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
    conn = RateLimitPlug.call(Plug.Test.conn(:post, "/"), :send)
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

    test "send is limited on both paths and an edit does not count against it", ctx do
      %{conn: conn, room: room, user_id: user_id} = ctx
      exhaust(user_id, :send)
      message_id = Ecto.UUID.generate()

      for path <- ["/api/v1/rooms/#{room.id}/messages", "/api/rooms/#{room.id}/messages"] do
        sent = post(conn, path, %{"body" => "x", "client_message_id" => Ecto.UUID.generate()})

        assert %{"error" => %{"code" => "rate_limited", "details" => %{"retry_after" => seconds}}} =
                 json_response(sent, 429)

        assert get_resp_header(sent, "retry-after") == [Integer.to_string(seconds)]
      end

      edited = patch(conn, "/api/v1/rooms/#{room.id}/messages/#{message_id}", %{"body" => "y"})
      refute edited.status == 429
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
