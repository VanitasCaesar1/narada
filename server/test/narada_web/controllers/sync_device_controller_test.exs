defmodule NaradaWeb.SyncDeviceControllerTest do
  use NaradaWeb.ConnCase, async: true
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat
  alias Narada.TestToken

  setup %{conn: conn} do
    user_id = Ecto.UUID.generate()
    peer_id = Ecto.UUID.generate()

    room = direct_room_fixture(user_id, peer_id)

    conn = put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")
    %{conn: conn, user_id: user_id, peer_id: peer_id, room: room}
  end

  test "sync returns a signed full cursor then incremental changed room heads", context do
    full = context.conn |> get("/api/v1/sync") |> json_response(200)
    assert full["full_resync"]
    assert [%{"id" => room_id}] = full["data"]["rooms"]
    assert room_id == context.room.id

    {:ok, _message} = Chat.send_message(context.room.id, context.peer_id, %Send{body: "new"})

    incremental =
      context.conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
      |> get("/api/v1/sync", %{"cursor" => full["next_cursor"]})
      |> json_response(200)

    refute incremental["full_resync"]
    assert [%{"id" => ^room_id, "unread_count" => 1}] = incremental["data"]["rooms"]
    assert incremental["next_cursor"] != full["next_cursor"]
  end

  test "every unusable sync cursor is 409 sync_cursor_expired with empty details", context do
    salt = "user sync v1"
    sign = fn payload, opts -> Phoenix.Token.sign(NaradaWeb.Endpoint, salt, payload, opts) end
    month = 31 * 24 * 60 * 60

    cursors = [
      expired: sign.({context.user_id, 0}, signed_at: System.system_time(:second) - month),
      tampered: sign.({context.user_id, 0}, []) <> "x",
      foreign: sign.({context.peer_id, 0}, []),
      above_high_water: sign.({context.user_id, 10_000}, []),
      garbage: "not-a-cursor"
    ]

    for {name, cursor} <- cursors do
      body = context.conn |> get("/api/v1/sync", %{"cursor" => cursor}) |> json_response(409)

      assert %{"code" => "sync_cursor_expired", "status" => 409, "details" => details} =
               body["error"]

      assert details == %{}, "#{name}"
    end
  end

  test "a cursor that is not a string is invalid_request", context do
    body =
      context.conn
      |> get("/api/v1/sync", %{"cursor" => ["a"]})
      |> json_response(400)

    assert %{"code" => "invalid_request", "details" => %{"reason" => "invalid_cursor"}} =
             body["error"]
  end

  test "registers, checkpoints, lists, and revokes the current installation", context do
    installation_id = Ecto.UUID.generate()

    registered =
      context.conn
      |> put("/api/v1/devices/current", %{
        "installation_id" => installation_id,
        "platform" => "ios"
      })
      |> assert_response(200, "Device")

    assert registered["active"]

    checkpointed =
      context.conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
      |> patch("/api/v1/devices/current/checkpoints", %{
        "installation_id" => installation_id,
        "delivered_room_sequences" => [%{"room_id" => context.room.id, "sequence" => 0}]
      })
      |> assert_response(200, "Device")

    assert checkpointed["delivered_room_sequences"] == [
             %{"room_id" => context.room.id, "sequence" => 0}
           ]

    refute Map.has_key?(checkpointed, "last_applied_sync_sequence")

    assert [%{"installation_id" => ^installation_id}] =
             context.conn
             |> recycle()
             |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
             |> get("/api/v1/devices")
             |> json_response(200)
             |> Map.fetch!("data")

    assert context.conn
           |> recycle()
           |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
           |> delete("/api/v1/devices/current", %{"installation_id" => installation_id})
           |> response(204) == ""
  end

  test "a revoked installation cannot be registered again and its push token is cleared",
       context do
    installation_id = Ecto.UUID.generate()

    register = fn conn, id, extra ->
      conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
      |> put(
        "/api/v1/devices/current",
        Map.merge(%{"installation_id" => id, "platform" => "ios"}, extra)
      )
    end

    assert register.(context.conn, installation_id, %{"push_token" => "tok-1"})
           |> json_response(200)

    assert context.conn
           |> recycle()
           |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
           |> delete("/api/v1/devices/current", %{"installation_id" => installation_id})
           |> response(204) == ""

    assert %{push_token: nil, revoked_at: %DateTime{}} =
             Narada.Repo.get_by!(Narada.Devices.Device,
               user_id: context.user_id,
               installation_id: installation_id
             )

    assert %{"error" => %{"code" => "device_revoked", "status" => 403}} =
             register.(context.conn, installation_id, %{"push_token" => "tok-2"})
             |> json_response(403)

    assert %{revoked_at: %DateTime{}, push_token: nil} =
             Narada.Repo.get_by!(Narada.Devices.Device,
               user_id: context.user_id,
               installation_id: installation_id
             )

    fresh = Ecto.UUID.generate()

    assert %{"data" => %{"active" => true}} =
             register.(context.conn, fresh, %{"push_token" => "tok-3"}) |> json_response(200)
  end

  test "platform accepts any short lowercase token", context do
    for platform <-
          ~w(ios android web macos windows linux server my-cli_2) ++ [String.duplicate("a", 32)] do
      assert %{"data" => %{"platform" => ^platform}} =
               context.conn
               |> recycle()
               |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
               |> put("/api/v1/devices/current", %{
                 "installation_id" => Ecto.UUID.generate(),
                 "platform" => platform
               })
               |> json_response(200)
    end
  end

  test "platform rejects uppercase, empty, too long and invalid characters", context do
    for platform <- ["MacOS", "", String.duplicate("a", 33), "mac os", "linux!", "ios\n"] do
      assert %{
               "error" => %{
                 "code" => "validation_failed",
                 "details" => %{"fields" => [%{"field" => "platform"}]}
               }
             } =
               context.conn
               |> recycle()
               |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
               |> put("/api/v1/devices/current", %{
                 "installation_id" => Ecto.UUID.generate(),
                 "platform" => platform
               })
               |> json_response(422)
    end
  end
end
