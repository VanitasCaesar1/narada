defmodule NaradaWeb.RoomControllerTest do
  use NaradaWeb.ConnCase, async: true
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat
  alias Narada.TestToken

  setup %{conn: conn} do
    user_id = Ecto.UUID.generate()
    peer_id = Ecto.UUID.generate()

    room =
      room_fixture(%{kind: "direct"}, [
        %{user_id: user_id, role: "member"},
        %{user_id: peer_id, role: "member"}
      ])

    conn = put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")
    %{conn: conn, room: room, user_id: user_id, peer_id: peer_id}
  end

  test "v1 send orders and idempotently returns the same complete message on retry",
       context do
    %{conn: conn, room: room, peer_id: peer_id} = context
    client_message_id = Ecto.UUID.generate()
    body = %{"body" => "rest retry", "client_message_id" => client_message_id}

    first = conn |> post("/api/v1/rooms/#{room.id}/messages", body) |> json_response(201)
    unread = Chat.get_member(room.id, peer_id).unread_count
    second = conn |> post("/api/v1/rooms/#{room.id}/messages", body) |> json_response(201)

    assert first == second
    assert first["data"]["client_message_id"] == client_message_id
    assert first["data"]["room_id"] == room.id
    assert Map.has_key?(first["data"], "receipts")
    assert Chat.get_member(room.id, peer_id).unread_count == unread

    conflict =
      conn
      |> post("/api/v1/rooms/#{room.id}/messages", %{
        body
        | "body" => "different payload"
      })
      |> json_response(422)

    assert conflict["error"]["code"] == "operation_conflict"
  end

  describe "send with attachments" do
    test "attaches in one call and shows the files on every read path", context do
      %{conn: conn, room: room, user_id: user_id} = context
      first = verified_upload!(room.id, user_id, filename: "first.pdf")
      second = verified_upload!(room.id, user_id, filename: "second.pdf")

      body = %{
        "body" => "two files",
        "client_message_id" => Ecto.UUID.generate(),
        "attachments" => [second.id, first.id]
      }

      sent = conn |> post("/api/v1/rooms/#{room.id}/messages", body) |> json_response(201)
      names = fn attachments -> Enum.map(attachments, & &1["filename"]) end

      assert names.(sent["data"]["attachments"]) == ["second.pdf", "first.pdf"]

      assert Enum.map(sent["data"]["attachments"], &Map.keys/1) |> Enum.map(&Enum.sort/1) ==
               List.duplicate(~w(content_type filename id metadata size_bytes), 2)

      assert sent["data"]["custom"] == %{}

      assert conn |> post("/api/v1/rooms/#{room.id}/messages", body) |> json_response(201) ==
               sent

      history = conn |> get("/api/v1/rooms/#{room.id}/history") |> json_response(200)
      assert [%{"attachments" => from_history}] = history["data"]
      assert from_history == sent["data"]["attachments"]

      events =
        conn |> get("/api/v1/rooms/#{room.id}/events?after_sequence=0") |> json_response(200)

      assert [%{"type" => "message.created", "payload" => payload}] = events["data"]
      assert payload["attachments"] == sent["data"]["attachments"]

      different = %{body | "attachments" => [first.id]}

      assert %{"error" => %{"code" => "operation_conflict"}} =
               conn |> post("/api/v1/rooms/#{room.id}/messages", different) |> json_response(422)
    end

    test "names the reason of each bad list and refuses a bad session", context do
      %{conn: conn, room: room, peer_id: peer_id} = context
      path = "/api/v1/rooms/#{room.id}/messages"
      send = &Map.merge(%{"body" => "x", "client_message_id" => Ecto.UUID.generate()}, &1)

      eleven = for _ <- 1..11, do: Ecto.UUID.generate()
      id = Ecto.UUID.generate()

      for {attachments, reason} <- [
            {eleven, "too_many_attachments"},
            {[id, id], "invalid_upload_ids"},
            {["nope"], "invalid_upload_ids"},
            {id, "invalid_upload_ids"}
          ] do
        assert %{"error" => %{"code" => "invalid_request", "details" => %{"reason" => ^reason}}} =
                 conn |> post(path, send.(%{"attachments" => attachments})) |> json_response(400)
      end

      foreign = verified_upload!(room.id, peer_id)

      for bad <- [foreign.id, Ecto.UUID.generate()] do
        assert %{"error" => %{"code" => "upload_invalid_state"}} =
                 conn |> post(path, send.(%{"attachments" => [bad]})) |> json_response(409)
      end

      assert %{"data" => []} =
               conn |> get("/api/v1/rooms/#{room.id}/history") |> json_response(200)
    end
  end

  describe "hide message" do
    setup %{room: room, peer_id: peer_id} do
      {:ok, message} = Chat.send_message(room.id, peer_id, %Send{body: "hide me"})
      %{message: message}
    end

    defp hide_path(room, message), do: "/api/v1/rooms/#{room.id}/messages/#{message.id}/hide"

    test "hides the message for the caller only and is idempotent", context do
      %{conn: conn, room: room, message: message, user_id: user_id, peer_id: peer_id} = context

      assert conn |> post(hide_path(room, message)) |> response(204) == ""
      assert conn |> post(hide_path(room, message)) |> response(204) == ""

      assert Narada.Repo.get_by(Narada.Chat.MessageHide, message_id: message.id, user_id: user_id)

      peer_conn =
        conn |> recycle() |> put_req_header("authorization", "Bearer #{TestToken.sign(peer_id)}")

      history = peer_conn |> get("/api/v1/rooms/#{room.id}/history") |> json_response(200)
      assert message.id in Enum.map(history["data"], & &1["id"])

      mine = conn |> get("/api/v1/rooms/#{room.id}/history") |> json_response(200)
      refute message.id in Enum.map(mine["data"], & &1["id"])
    end

    test "answers the same errors as the message:hide event", context do
      %{conn: conn, room: room, message: message} = context
      stranger = Ecto.UUID.generate()

      assert %{"error" => %{"code" => "message_not_found", "status" => 404}} =
               conn
               |> post("/api/v1/rooms/#{room.id}/messages/#{Ecto.UUID.generate()}/hide")
               |> json_response(404)

      assert %{"error" => %{"code" => "message_not_found"}} =
               conn |> post("/api/v1/rooms/#{room.id}/messages/bad/hide") |> json_response(404)

      assert %{"error" => %{"code" => "room_not_found"}} =
               conn
               |> post("/api/v1/rooms/#{Ecto.UUID.generate()}/messages/#{message.id}/hide")
               |> json_response(404)

      outsider =
        conn
        |> recycle()
        |> put_req_header("authorization", "Bearer #{TestToken.sign(stranger)}")

      assert %{"error" => %{"code" => "room_not_found", "status" => 404}} =
               outsider |> post(hide_path(room, message)) |> json_response(404)

      {:ok, _} =
        Chat.delete_message(context.peer_id, room.id, %Narada.Chat.MessageParams.Delete{
          operation_id: Ecto.UUID.generate(),
          message_id: message.id,
          expected_revision: message.revision
        })

      assert %{"error" => %{"code" => "message_deleted"}} =
               conn |> post(hide_path(room, message)) |> json_response(422)
    end

    test "requires authentication", %{room: room, message: message} do
      conn = build_conn() |> post(hide_path(room, message))
      assert %{"error" => %{"code" => "unauthorized"}} = json_response(conn, 401)
    end
  end

  test "authenticated read endpoint marks a room message read", context do
    %{conn: conn, room: room, user_id: user_id, peer_id: peer_id} = context
    assert {:ok, message} = Chat.send_message(room.id, peer_id, %Send{body: "please read"})
    assert Chat.get_member(room.id, user_id).unread_count == 1

    response =
      conn
      |> post("/api/v1/rooms/#{room.id}/read", %{"message_id" => message.id})
      |> json_response(200)

    assert response == %{
             "data" => %{
               "room_id" => room.id,
               "message_id" => message.id,
               "read" => true,
               "read_at" => response["data"]["read_at"],
               "unread_count" => 0,
               "last_read_sequence" => message.sequence,
               "high_water_sequence" => message.sequence
             }
           }

    assert is_binary(response["data"]["read_at"])
    assert Chat.get_member(room.id, user_id).unread_count == 0
  end

  test "v1 history and event replay use bounded sequence cursors", context do
    %{conn: conn, room: room, peer_id: peer_id} = context
    for body <- ~w(one two three), do: Chat.send_message(room.id, peer_id, %Send{body: body})

    history =
      conn
      |> get("/api/v1/rooms/#{room.id}/history?after_sequence=0&limit=2")
      |> json_response(200)

    assert Enum.map(history["data"], & &1["sequence"]) == [1, 2]
    assert history["next_after_sequence"] == 2
    assert history["has_more"]

    replay =
      conn
      |> get("/api/v1/rooms/#{room.id}/events?after_sequence=0&limit=2")
      |> json_response(200)

    assert Enum.map(replay["data"], & &1["sequence"]) == [1, 2]
    assert replay["next_after_sequence"] == 2
    assert replay["high_water_sequence"] == 3

    error =
      conn
      |> get("/api/v1/rooms/#{room.id}/history?after_sequence=4")
      |> json_response(409)

    assert error["error"]["code"] == "cursor_after_high_water"
    assert error["error"]["details"] == %{"high_water_sequence" => 3}
  end

  test "room show carries kind and policy, and no type or flat capability keys", context do
    %{conn: conn, room: room, user_id: user_id} = context

    data = conn |> get("/api/v1/rooms/#{room.id}") |> assert_response(200, "Room")

    assert data["kind"] == "direct"

    assert Enum.sort(Map.keys(data)) ==
             Enum.sort(~w(id kind external_key name last_message_at last_message_preview
                          last_message_sender_id last_message_sequence unread_count high_water_sequence
                          last_read_sequence membership_generation history_start_sequence
                          notifications_muted archived hidden version members policy))

    assert %{
             "permissions" => permissions,
             "frozen" => false,
             "send_until" => nil,
             "send_blocked" => false
           } = data["policy"]

    assert Map.keys(permissions) |> Enum.sort() ==
             Enum.sort(~w(send react edit_own delete_own hide_message hide_room mute archive
                          leave remove_member))

    assert permissions["send"] == true
    assert permissions["edit_own"] == 900
    assert permissions["leave"] == false

    freeze_room!(room)
    until = DateTime.add(DateTime.utc_now(), 3600, :second)
    room |> Ecto.Changeset.change(send_until: until) |> Narada.Repo.update!()

    room.id
    |> Chat.get_member(user_id)
    |> Narada.Chat.RoomMember.changeset(%{send_blocked: true})
    |> Narada.Repo.update!()

    policy =
      conn |> get("/api/v1/rooms/#{room.id}") |> json_response(200) |> get_in(["data", "policy"])

    assert policy["frozen"] == true
    assert policy["send_blocked"] == true
    assert policy["send_until"] == DateTime.to_iso8601(until)
    assert policy["permissions"]["send"] == false
    assert policy["permissions"]["edit_own"] == false
    assert policy["permissions"]["mute"] == true

    [inbox_room] = conn |> get("/api/v1/inbox") |> json_response(200) |> Map.fetch!("data")
    assert inbox_room["kind"] == "direct"
    assert inbox_room["policy"] == policy
  end

  test "v1 history requires authentication", %{room: room} do
    response =
      build_conn()
      |> get("/api/v1/rooms/#{room.id}/history")
      |> json_response(401)

    assert response["error"]["code"] == "unauthorized"
  end

  test "read endpoint rejects a message from another room", context do
    %{conn: conn, room: room, user_id: user_id, peer_id: peer_id} = context

    other_room =
      room_fixture(%{kind: "direct"}, [
        %{user_id: user_id, role: "member"},
        %{user_id: peer_id, role: "member"}
      ])

    assert {:ok, message} = Chat.send_message(other_room.id, peer_id, %Send{body: "other"})

    response =
      conn
      |> post("/api/v1/rooms/#{room.id}/read", %{"message_id" => message.id})
      |> json_response(404)

    assert response["error"]["code"] == "message_not_found"
  end

  test "read endpoint requires authentication", %{room: room} do
    response =
      build_conn()
      |> post("/api/v1/rooms/#{room.id}/read", %{"message_id" => Ecto.UUID.generate()})
      |> json_response(401)

    assert response["error"]["code"] == "unauthorized"
  end
end
