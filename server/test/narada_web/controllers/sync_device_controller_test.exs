defmodule NaradaWeb.SyncDeviceControllerTest do
  use NaradaWeb.ConnCase, async: true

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
    assert [%{"id" => room_id}] = full["rooms"]
    assert room_id == context.room.id

    {:ok, _message} = Chat.send_message(context.room.id, context.peer_id, %{body: "new"})

    incremental =
      context.conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
      |> get("/api/v1/sync", %{"cursor" => full["next_cursor"]})
      |> json_response(200)

    refute incremental["full_resync"]
    assert [%{"id" => ^room_id, "unread_count" => 1}] = incremental["rooms"]
    assert incremental["next_cursor"] != full["next_cursor"]
  end

  test "registers, checkpoints, lists, and revokes the current installation", context do
    installation_id = Ecto.UUID.generate()

    registered =
      context.conn
      |> put("/api/v1/devices/current", %{
        "installation_id" => installation_id,
        "platform" => "ios"
      })
      |> json_response(201)

    assert registered["data"]["active"]

    checkpointed =
      context.conn
      |> recycle()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(context.user_id)}")
      |> patch("/api/v1/devices/current/checkpoints", %{
        "installation_id" => installation_id,
        "last_applied_sync_sequence" => 1,
        "delivered_room_sequences" => %{context.room.id => 0}
      })
      |> json_response(200)

    assert checkpointed["data"]["last_applied_sync_sequence"] == 1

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
           |> json_response(201)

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

    assert %{"error" => %{"code" => 403, "message" => "device_revoked"}} =
             register.(context.conn, installation_id, %{"push_token" => "tok-2"})
             |> json_response(403)

    assert %{revoked_at: %DateTime{}, push_token: nil} =
             Narada.Repo.get_by!(Narada.Devices.Device,
               user_id: context.user_id,
               installation_id: installation_id
             )

    fresh = Ecto.UUID.generate()

    assert %{"data" => %{"active" => true}} =
             register.(context.conn, fresh, %{"push_token" => "tok-3"}) |> json_response(201)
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
               |> json_response(201)
    end
  end

  test "platform rejects uppercase, empty, too long and invalid characters", context do
    for platform <- ["MacOS", "", String.duplicate("a", 33), "mac os", "linux!", "ios\n"] do
      assert %{"error" => %{"code" => 422, "message" => "invalid", "fields" => ["platform"]}} =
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
