defmodule NaradaWeb.WireShapesTest do
  @moduledoc """
  The wire shapes across transports: channel replies equal the HTTP `data`, every shape
  validates against its component schema, and the wire rules (no `inserted_at`, six-digit UTC
  timestamps) hold for public bodies.
  """
  use NaradaWeb.ChannelCase, async: false
  alias Narada.Chat.MessageParams.Send

  import Phoenix.ConnTest, except: [connect: 3]
  import Plug.Conn, only: [put_req_header: 3]

  alias Narada.{Chat, TestToken}
  alias NaradaWeb.UserSocket

  setup do
    u1 = Ecto.UUID.generate()
    u2 = Ecto.UUID.generate()
    room = direct_room_fixture(u1, u2)
    %{u1: u1, u2: u2, room: room}
  end

  defp api(user_id),
    do: put_req_header(build_conn(), "authorization", "Bearer #{TestToken.sign(user_id)}")

  defp join_room(user_id, room_id) do
    {:ok, socket} = connect(UserSocket, %{}, socket_params(user_id))
    {:ok, reply, socket} = subscribe_and_join(socket, "room:#{room_id}", %{})
    {reply, socket}
  end

  defp reply!(socket, event, payload) do
    ref = push(socket, event, payload)
    assert_reply ref, :ok, reply, 5_000
    reply
  end

  test "a send with attachments has the same Message shape on both transports", ctx do
    %{u1: u1, room: room} = ctx
    {_reply, socket} = join_room(u1, room.id)
    upload = verified_upload!(room.id, u1)

    send_body = %{
      "body" => "file",
      "type" => "text",
      "custom" => %{},
      "silent" => false,
      "attachments" => [upload.id],
      "client_message_id" => Ecto.UUID.generate()
    }

    http =
      api(u1)
      |> post("/api/v1/rooms/#{room.id}/messages", send_body)
      |> assert_response(201, "Message")

    assert [%{"id" => _, "filename" => "scan.pdf"}] = http["attachments"]

    chan = reply!(socket, "message:send", send_body)
    assert assert_schema(chan, "Message") == http
  end

  test "channel replies equal the HTTP data for send, react, edit, delete and read", ctx do
    %{u1: u1, u2: u2, room: room} = ctx
    {_reply, socket} = join_room(u1, room.id)

    # Both transports get every field, so the replay on the channel has the same fingerprint.
    send_body = %{
      "body" => "one",
      "type" => "text",
      "custom" => %{},
      "silent" => false,
      "client_message_id" => Ecto.UUID.generate()
    }

    # send
    http =
      api(u1)
      |> post("/api/v1/rooms/#{room.id}/messages", send_body)
      |> assert_response(201, "Message")

    chan = reply!(socket, "message:send", send_body)
    assert assert_schema(chan, "Message") == http

    # reaction set
    op = Ecto.UUID.generate()
    path = "/api/v1/rooms/#{room.id}/messages/#{http["id"]}"
    body = %{"operation_id" => op, "emoji" => "👍", "present" => true}
    data = api(u1) |> put(path <> "/reaction", body) |> json_response(200) |> Map.fetch!("data")
    chan = reply!(socket, "reaction:set", Map.put(body, "message_id", http["id"]))
    assert wire(chan) == data
    assert data == %{"state" => "added", "present" => true}

    # edit
    op = Ecto.UUID.generate()
    body = %{"body" => "edited", "expected_revision" => 1, "operation_id" => op}
    http = api(u1) |> patch(path, body) |> assert_response(200, "Message")
    chan = reply!(socket, "message:edit", Map.put(body, "message_id", http["id"]))
    assert assert_schema(chan, "Message") == http
    assert http["revision"] == 2

    # delete
    op = Ecto.UUID.generate()
    body = %{"expected_revision" => 2, "operation_id" => op}
    http = api(u1) |> delete(path, body) |> assert_response(200, "Message")
    chan = reply!(socket, "message:delete", Map.put(body, "message_id", http["id"]))
    assert assert_schema(chan, "Message") == http
    assert http["deleted_at"]

    # read
    {:ok, theirs} = Chat.send_message(room.id, u2, %Send{body: "read me"})
    {_reply, socket1} = join_room(u1, room.id)

    http =
      api(u1)
      |> post("/api/v1/rooms/#{room.id}/read", %{"message_id" => theirs.id})
      |> assert_response(200, "ReadState")

    chan = reply!(socket1, "receipt:read", %{"message_id" => theirs.id})
    assert assert_schema(chan, "ReadState") == http
    assert http["read"] == true
    assert http["unread_count"] == 0
  end

  test "typing, hide and delivered reply with an empty object", ctx do
    %{u1: u1, u2: u2, room: room} = ctx
    {:ok, theirs} = Chat.send_message(room.id, u2, %Send{body: "hi"})
    {_reply, socket} = join_room(u1, room.id)

    assert reply!(socket, "typing", %{"typing" => true}) == %{}
    assert reply!(socket, "typing", %{"typing" => false}) == %{}
    assert reply!(socket, "receipt:delivered", %{"message_id" => theirs.id}) == %{}
    assert reply!(socket, "message:hide", %{"message_id" => theirs.id}) == %{}
  end

  test "the join reply validates and read_watermarks is an array", ctx do
    %{u1: u1, u2: u2, room: room} = ctx
    {:ok, theirs} = Chat.send_message(room.id, u2, %Send{body: "hi"})
    {:ok, _} = Chat.mark_read(theirs.id, u1, room.id)

    {reply, _socket} = join_room(u1, room.id)
    reply = assert_schema(reply, "RoomJoinReply")

    assert is_list(reply["read_watermarks"])

    assert Enum.sort_by(reply["read_watermarks"], & &1["user_id"]) ==
             Enum.sort_by(
               [
                 %{"room_id" => room.id, "user_id" => u1, "last_read_sequence" => 1},
                 %{"room_id" => room.id, "user_id" => u2, "last_read_sequence" => 0}
               ],
               & &1["user_id"]
             )

    assert_wire_timestamps(reply)
  end

  test "receipts and read positions arrive as Receipt and Watermark", ctx do
    %{u1: u1, u2: u2, room: room} = ctx
    {_reply, _socket} = join_room(u1, room.id)
    {_reply, socket2} = join_room(u2, room.id)
    {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "hello"})

    assert reply!(socket2, "receipt:delivered", %{"message_id" => message.id}) == %{}
    assert_push "receipt.delivered", delivered, 5_000
    delivered = assert_schema(delivered, "Receipt")
    assert delivered["message_id"] == message.id
    assert delivered["room_id"] == room.id
    assert delivered["user_id"] == u2
    assert delivered["delivered_at"]
    assert delivered["read_at"] == nil

    reply!(socket2, "receipt:read", %{"message_id" => message.id})
    assert_push "receipt.read", read, 5_000

    assert assert_schema(read, "Watermark") == %{
             "room_id" => room.id,
             "user_id" => u2,
             "last_read_sequence" => 1
           }

    history = api(u1) |> get("/api/v1/rooms/#{room.id}/history") |> json_response(200)
    assert_schema(history, "HistoryPage")
    [with_receipts] = history |> Map.fetch!("data") |> Enum.map(&assert_schema(&1, "Message"))

    assert [%{"user_id" => ^u2, "delivered_at" => _, "read_at" => _} = receipt] =
             with_receipts["receipts"]

    assert_schema(receipt, "Receipt")
    assert_wire_timestamps(with_receipts)
  end

  test "events validate as RoomEvent in replay and live", ctx do
    %{u1: u1, room: room} = ctx
    {_reply, _socket} = join_room(u1, room.id)
    {:ok, _message} = Chat.send_message(room.id, u1, %Send{body: "event"})

    assert_push "room.event", live, 5_000
    assert_schema(live, "RoomEvent")

    page =
      api(u1) |> get("/api/v1/rooms/#{room.id}/events?after_sequence=0") |> json_response(200)

    assert_schema(page, "EventsPage")
    assert [%{"type" => "message.created"} = event] = page["data"]
    assert assert_schema(event, "RoomEvent") == wire(live)
    assert_wire_timestamps(page, except: ["payload"])
  end

  test "GET /api/v1/rooms/:id, /api/v1/inbox and /sync items validate against Room", ctx do
    %{u1: u1, u2: u2, room: room} = ctx
    {:ok, _} = Chat.send_message(room.id, u2, %Send{body: "inbox"})

    shown = api(u1) |> get("/api/v1/rooms/#{room.id}") |> assert_response(200, "Room")
    assert shown["last_message_preview"] == "inbox"

    inbox = api(u1) |> get("/api/v1/inbox") |> json_response(200)
    assert_schema(inbox, "InboxPage")
    assert [listed] = inbox["data"]
    assert assert_schema(listed, "Room") == shown

    sync = api(u1) |> get("/api/v1/sync") |> json_response(200)
    assert_schema(sync, "SyncPage")
    assert [synced] = sync["data"]["rooms"]
    assert assert_schema(synced, "Room") == shown

    assert [%{"user_id" => _, "role" => _} = member | _] = shown["members"]
    assert_schema(member, "Member")
    assert member["subject"] == subject_for(member["user_id"])
    refute Map.has_key?(member, "last_read_sequence")
    assert_wire_timestamps(%{"shown" => shown, "sync" => sync})
  end

  test "PUT /devices/current returns 200 on create and on update", ctx do
    attrs = %{"installation_id" => Ecto.UUID.generate(), "platform" => "ios"}

    first = api(ctx.u1) |> put("/api/v1/devices/current", attrs) |> assert_response(200, "Device")

    second =
      api(ctx.u1)
      |> put("/api/v1/devices/current", Map.put(attrs, "push_token", "t"))
      |> assert_response(200, "Device")

    assert first["id"] == second["id"]
    assert_wire_timestamps(second)
  end

  test "the socket ticket's expires_at is a six-digit UTC timestamp", ctx do
    device = device_fixture(ctx.u1)

    body =
      api(ctx.u1)
      |> post("/api/v1/socket-ticket", %{"device_id" => device.id})
      |> json_response(200)

    assert_wire_timestamps(body)
    assert body["data"]["expires_at"] =~ ~r/\.\d{6}Z\z/
  end

  test "an error body validates against Error", ctx do
    body = api(ctx.u1) |> get("/api/v1/rooms/#{Ecto.UUID.generate()}") |> json_response(404)
    assert_schema(body["error"], "Error")
  end
end
