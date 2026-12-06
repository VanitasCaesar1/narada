defmodule NaradaWeb.InboxChannelTest do
  use NaradaWeb.ChannelCase, async: false
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat
  alias NaradaWeb.UserSocket

  setup do
    user_id = Ecto.UUID.generate()
    peer_id = Ecto.UUID.generate()

    room =
      direct_room_fixture(%{user_id: user_id, role: "member", display_name: "A"}, %{
        user_id: peer_id,
        role: "member",
        display_name: "B"
      })

    {:ok, socket} = connect(UserSocket, %{}, socket_params(user_id))
    %{socket: socket, room: room, user_id: user_id, peer_id: peer_id}
  end

  test "only the authenticated user's topic can be joined", %{socket: socket} do
    assert {:error, error} = subscribe_and_join(socket, "inbox:#{Ecto.UUID.generate()}", %{})
    assert %{"code" => "forbidden", "status" => 403} = wire(error)
  end

  test "subscribers receive compact message and read updates", context do
    %{socket: socket, room: room, user_id: user_id, peer_id: peer_id} = context
    assert {:ok, _, _socket} = subscribe_and_join(socket, "inbox:#{user_id}", %{})

    {:ok, message} = Chat.send_message(room.id, peer_id, %Send{body: "inbox hello"})

    assert_push "inbox.updated", %{
      id: room_id,
      reason: "message.new",
      last_message_preview: "inbox hello",
      last_message_sender_id: ^peer_id,
      unread_count: 1,
      high_water_sequence: 1,
      last_read_sequence: 0,
      archived: false,
      hidden: false
    }

    assert room_id == room.id
    assert {:ok, _} = Chat.mark_read(message.id, user_id)

    assert_push "inbox.updated", %{
      id: ^room_id,
      reason: "receipt.read",
      unread_count: 0,
      high_water_sequence: 1,
      last_read_sequence: 1
    }
  end
end
