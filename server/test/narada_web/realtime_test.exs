defmodule NaradaWeb.RealtimeTest do
  use NaradaWeb.ChannelCase, async: false

  alias Narada.Chat
  alias Narada.Chat.MessageParams.Send
  alias Narada.Chat.{Receipt, RoomEvent}
  alias NaradaWeb.{Realtime, UserSocket}

  setup do
    u1 = Ecto.UUID.generate()
    u2 = Ecto.UUID.generate()
    room = group_room_fixture(u1, [u2])
    %{room: room, u1: u1, u2: u2}
  end

  defp join_as(user_id, room_id) do
    {:ok, socket} = connect(UserSocket, %{}, socket_params(user_id))
    {:ok, reply, socket} = subscribe_and_join(socket, "room:#{room_id}", %{})
    flush_presence()
    {reply, socket}
  end

  defp flush_presence do
    receive do
      %Phoenix.Socket.Message{event: "presence_" <> _} -> flush_presence()
      %Phoenix.Socket.Broadcast{event: "presence_" <> _} -> flush_presence()
    after
      100 -> :ok
    end
  end

  defp event(room_id, sequence) do
    %RoomEvent{
      id: Ecto.UUID.generate(),
      room_id: room_id,
      sequence: sequence,
      type: "message.created",
      actor_id: nil,
      message_id: nil,
      payload: %{"sequence" => sequence},
      inserted_at: DateTime.utc_now()
    }
  end

  test "server_events/0 and client_events/0 list the registry" do
    assert Realtime.server_events() ==
             ~w(room.event typing receipt.read receipt.delivered inbox.updated inbox.removed presence.updated)

    assert "message:send" in Realtime.client_events()["room"]
    refute "reaction:toggle" in Realtime.client_events()["room"]
  end

  test "sequence 6 then 5 are both pushed, in arrival order and unchanged", %{
    room: room,
    u1: u1
  } do
    {_reply, _socket} = join_as(u1, room.id)

    :ok = Realtime.room_event(room.id, event(room.id, 6))
    :ok = Realtime.room_event(room.id, event(room.id, 5))

    pushed =
      for _ <- 1..2 do
        assert_receive %Phoenix.Socket.Message{event: "room.event", payload: payload}, 5_000
        payload
      end

    assert Enum.map(pushed, & &1.sequence) == [6, 5]
    assert Enum.map(pushed, & &1.payload["sequence"]) == [6, 5]
  end

  test "every room payload encodes with Jason and carries room_id", %{room: room, u1: u1, u2: u2} do
    {_reply, _socket} = join_as(u1, room.id)
    {:ok, message} = Chat.send_message(room.id, u2, %Send{body: "hello"})

    assert_push "room.event", live, 5_000
    assert live.room_id == room.id
    assert_schema(live, "RoomEvent")

    :ok =
      Realtime.receipt_delivered(room.id, %Receipt{
        message_id: message.id,
        user_id: u2,
        delivered_at: DateTime.utc_now()
      })

    assert_push "receipt.delivered", delivered, 5_000
    assert wire(delivered)["room_id"] == room.id
    assert_schema(delivered, "ReceiptDelivered")

    :ok = Realtime.receipt_read(room.id, %{user_id: u2, last_read_sequence: 2})
    assert_push "receipt.read", read, 5_000
    assert wire(read)["room_id"] == room.id
    assert_schema(read, "ReceiptRead")
  end

  test "typing reaches the other members as a TypingEvent with room_id", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    {_reply, socket} = join_as(u1, room.id)
    {_reply, _socket2} = join_as(u2, room.id)

    ref = push(socket, "typing", %{"typing" => true})
    assert_reply ref, :ok, %{}

    assert_broadcast "typing", payload, 5_000
    assert payload == %{room_id: room.id, user_id: u1, typing: true}
    assert_schema(payload, "TypingEvent")
  end

  test "a read pushes receipt.read with a watermark and no unread.updated", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    {:ok, message} = Chat.send_message(room.id, u2, %Send{body: "hi"})
    {_reply, socket} = join_as(u1, room.id)

    ref = push(socket, "receipt:read", %{"message_id" => message.id})
    assert_reply ref, :ok, _
    assert_push "receipt.read", %{user_id: ^u1, last_read_sequence: sequence} = mark, 5_000
    assert sequence == message.sequence
    assert_schema(mark, "Watermark")
    refute_push "unread.updated", _, 200
  end

  test "a removed member's channel closes and the others stay open", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    {_reply, admin_socket} = join_as(u1, room.id)
    {_reply, member_socket} = join_as(u2, room.id)
    admin_monitor = Process.monitor(admin_socket.channel_pid)
    member_monitor = Process.monitor(member_socket.channel_pid)

    assert {:ok, _} = Chat.remove_member(room.id, u1, u2)

    assert_receive {:DOWN, ^member_monitor, :process, _, :normal}, 5_000
    refute_receive {:DOWN, ^admin_monitor, :process, _, _}, 200

    ref =
      push(admin_socket, "message:send", %{
        "body" => "alive",
        "client_message_id" => Ecto.UUID.generate()
      })

    assert_reply ref, :ok, %{body: "alive"}, 5_000
  end

  test "an event committed during a join is pushed or covered by the reply", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    sender =
      Task.async(fn ->
        {:ok, message} = Chat.send_message(room.id, u2, %Send{body: "racing"})
        message
      end)

    {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))
    {:ok, reply, _socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
    message = Task.await(sender)

    covered? = reply.high_water_sequence >= message.sequence

    pushed? =
      receive do
        %Phoenix.Socket.Message{event: "room.event", payload: %{message_id: id}}
        when id == message.id ->
          true
      after
        1_000 -> false
      end

    assert covered? or pushed?
  end
end
