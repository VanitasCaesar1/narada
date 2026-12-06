defmodule NaradaWeb.InboxChannelTest do
  use NaradaWeb.ChannelCase, async: false
  import Ecto.Query

  alias Narada.Chat.MessageParams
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
      reason: "message.created",
      message_id: nil,
      room: %{
        id: room_id,
        last_message_preview: "inbox hello",
        last_message_sender_id: ^peer_id,
        unread_count: 1,
        high_water_sequence: 1,
        last_read_sequence: 0,
        archived: false,
        hidden: false
      }
    }

    assert room_id == room.id
    assert {:ok, _} = Chat.mark_read(message.id, user_id)

    assert_push "inbox.updated", %{
      reason: "receipt.read",
      room: %{id: ^room_id, unread_count: 0, high_water_sequence: 1, last_read_sequence: 1}
    }
  end

  test "the inbox topic takes no client events", %{socket: socket, user_id: user_id} do
    {:ok, _, socket} = subscribe_and_join(socket, "inbox:#{user_id}", %{})
    ref = push(socket, "anything", %{})
    assert_reply ref, :error, error

    assert %{"code" => "invalid_request", "details" => %{"reason" => "unknown_event"}} =
             wire(error)
  end

  describe "reasons and recipients" do
    setup do
      [a, b, c] = for _ <- 1..3, do: Ecto.UUID.generate()
      listeners = Map.new([a, b, c], &{&1, listen(&1)})
      room = group_room_fixture(a, [b, c])
      # The founding members learn about the room through `membership.joined`.
      for user <- [a, b, c], do: assert_updated(user, "membership.joined", room.id)
      %{a: a, b: b, c: c, room: room, listeners: listeners}
    end

    test "message, edit and delete reach every active member", ctx do
      %{a: a, b: b, c: c, room: room} = ctx
      {:ok, message} = Chat.send_message(room.id, a, %Send{body: "hi"})
      for user <- [a, b, c], do: assert_updated(user, "message.created", room.id)

      {:ok, _} = edit_message(message.id, a, room.id, "hi again")
      for user <- [a, b, c], do: assert_updated(user, "message.edited", room.id)

      {:ok, _} = delete_message(message.id, a, room.id)
      for user <- [a, b, c], do: assert_updated(user, "message.deleted", room.id)
    end

    test "hiding a message tells only the hider, with the message id", ctx do
      %{a: a, b: b, c: c, room: room} = ctx
      {:ok, message} = Chat.send_message(room.id, a, %Send{body: "hi"})
      for user <- [a, b, c], do: assert_updated(user, "message.created", room.id)

      assert {:ok, _} = Chat.hide_message(message.id, b, room.id)

      assert %{message_id: message_id} = assert_updated(b, "message.hidden", room.id)
      assert message_id == message.id
      refute_receive {:inbox, ^a, _, _}, 100
      refute_receive {:inbox, ^c, _, _}, 100

      assert [%{"message_id" => ^message_id}] =
               Narada.Repo.all(
                 from s in Narada.Sync.UserSyncEvent,
                   where: s.user_id == ^b and s.type == "message.hidden",
                   select: s.payload
               )
    end

    test "a read tells only the reader", ctx do
      %{a: a, b: b, c: c, room: room} = ctx
      {:ok, message} = Chat.send_message(room.id, a, %Send{body: "hi"})
      for user <- [a, b, c], do: assert_updated(user, "message.created", room.id)

      assert {:ok, _} = Chat.mark_read(message.id, b)
      assert_updated(b, "receipt.read", room.id)
      refute_receive {:inbox, ^a, _, _}, 100
      refute_receive {:inbox, ^c, _, _}, 100
    end

    test "a departing member gets exactly inbox.removed, the others membership.left", ctx do
      %{a: a, b: b, c: c, room: room} = ctx
      assert {:ok, _} = Chat.remove_member(room.id, c, c)

      assert_receive {:inbox, ^c, "inbox.removed", removed}
      assert %{id: room_id, reason: "left", version: version} = removed
      assert room_id == room.id
      assert Map.keys(removed) |> Enum.sort() == [:id, :reason, :version]
      assert is_integer(version)
      assert_schema(removed, "InboxRemoved")

      for user <- [a, b], do: assert_updated(user, "membership.left", room.id)
      refute_receive {:inbox, ^c, _, _}, 100
    end

    test "inbox.removed carries the version /sync reports for the same removal", ctx do
      %{b: b, c: c, room: room} = ctx

      for {user, remove, reason} <- [
            {c, fn -> Chat.remove_member(room.id, c, c) end, "left"},
            {b, fn -> Chat.hide_room(room.id, b) end, "hidden"}
          ] do
        {:ok, %{next_cursor: cursor}} = Narada.Sync.fetch(user, nil, [])
        assert {:ok, _} = remove.()

        assert_receive {:inbox, ^user, "inbox.removed", %{reason: ^reason, version: version}}
        {:ok, %{removals: removals}} = Narada.Sync.fetch(user, cursor, [])
        assert [%{id: room_id, reason: ^reason, version: ^version}] = removals
        assert room_id == room.id
      end
    end

    test "hiding a room gives the hider inbox.removed hidden and nobody else anything", ctx do
      %{a: a, b: b, c: c, room: room} = ctx
      assert {:ok, _} = Chat.hide_room(room.id, b)

      assert_receive {:inbox, ^b, "inbox.removed", %{id: room_id, reason: "hidden", version: v}}
      assert room_id == room.id
      assert is_integer(v)
      refute_receive {:inbox, ^a, _, _}, 100
      refute_receive {:inbox, ^c, _, _}, 100
    end

    test "a hidden room gets no push for silent messages, edits or reactions", ctx do
      %{a: a, b: b, c: c, room: room} = ctx
      {:ok, message} = Chat.send_message(room.id, a, %Send{body: "hi"})
      for user <- [a, b, c], do: assert_updated(user, "message.created", room.id)

      assert {:ok, _} = Chat.hide_room(room.id, b)
      assert_receive {:inbox, ^b, "inbox.removed", _}
      {:ok, %{next_cursor: cursor}} = Narada.Sync.fetch(b, nil, [])

      {:ok, _} = Chat.send_message(room.id, a, %Send{body: "quiet", silent: true})
      {:ok, _} = edit_message(message.id, a, room.id, "edited")

      {:ok, _} =
        Chat.set_reaction(a, room.id, %MessageParams.Reaction{
          operation_id: Ecto.UUID.generate(),
          message_id: message.id,
          emoji: "👍",
          present: true
        })

      # a and c hear about the edit; b hears nothing.
      for user <- [a, c], do: assert_updated(user, "message.edited", room.id)
      refute_receive {:inbox, ^b, _, _}, 200

      # /sync, by cursor and as a snapshot, returns the room only as a hidden removal.
      assert {:ok, page} = Narada.Sync.fetch(b, cursor, [])
      assert page.rooms == []
      assert [%{id: room_id, reason: "hidden", version: version}] = page.removals
      assert room_id == room.id and is_integer(version)

      assert {:ok, %{rooms: [], full_resync: true}} = Narada.Sync.fetch(b, nil, [])

      # A message that is not silent brings the room back.
      {:ok, _} = Chat.send_message(room.id, a, %Send{body: "back"})
      assert %{room: %{hidden: false}} = assert_updated(b, "message.created", room.id)
      assert {:ok, page} = Narada.Sync.fetch(b, cursor, [])
      assert [%{room: %{id: ^room_id}}] = page.rooms
      assert page.removals == []
    end
  end

  describe "versions" do
    setup do
      [a, b] = for _ <- 1..2, do: Ecto.UUID.generate()
      listen_a = listen(a)
      listen_b = listen(b)
      room = group_room_fixture(a, [b])
      assert_updated(a, "membership.joined", room.id)
      assert_updated(b, "membership.joined", room.id)
      %{a: a, b: b, room: room, listeners: [listen_a, listen_b]}
    end

    test "pushes for one user increase, and a snapshot is at least as new as an earlier push",
         %{a: a, b: b, room: room} do
      {:ok, _} = Chat.send_message(room.id, a, %Send{body: "one"})
      %{room: %{version: first}} = assert_updated(b, "message.created", room.id)
      {:ok, _} = Chat.send_message(room.id, a, %Send{body: "two"})
      %{room: %{version: second}} = assert_updated(b, "message.created", room.id)
      assert second > first

      assert {:ok, %{rooms: [%{version: snapshot}]}} = Narada.Sync.fetch(b, nil, [])
      assert snapshot >= second
      assert [%{version: ^snapshot}] = Enum.map(Chat.list_inbox(b), &%{version: &1.version})
    end

    test "a client keeping the newest version leaves the newer room after reordered pushes",
         %{a: a, b: b, room: room} do
      {:ok, _} = Chat.send_message(room.id, a, %Send{body: "one"})
      older = assert_updated(b, "message.created", room.id)
      {:ok, _} = Chat.send_message(room.id, a, %Send{body: "two"})
      newer = assert_updated(b, "message.created", room.id)

      store = Enum.reduce([newer, older], %{}, &client_apply(&2, &1))
      assert store[room.id].last_message_preview == "two"
    end

    test "an update built before a leave is ignored once inbox.removed arrived",
         %{a: a, b: b, room: room} do
      {:ok, _} = Chat.send_message(room.id, a, %Send{body: "one"})
      before_leave = assert_updated(b, "message.created", room.id)

      assert {:ok, _} = Chat.remove_member(room.id, b, b)
      assert_receive {:inbox, ^b, "inbox.removed", removed}
      assert removed.version > before_leave.room.version

      {store, tombstones} =
        client_apply_all(%{}, %{}, [{:removed, removed}, {:updated, before_leave}])

      assert store == %{}
      assert tombstones[room.id] == removed.version
    end
  end

  # The client rules of the protocol: replace a stored room only when `version` is at least
  # the stored one; keep a tombstone per removal and ignore updates not newer than it.
  defp client_apply(store, %{room: room}) do
    case store[room.id] do
      %{version: stored} when stored > room.version -> store
      _ -> Map.put(store, room.id, room)
    end
  end

  defp client_apply_all(store, tombstones, events) do
    Enum.reduce(events, {store, tombstones}, fn
      {:removed, %{id: id, version: version}}, {store, tombstones} ->
        {Map.delete(store, id), Map.put(tombstones, id, version)}

      {:updated, %{room: room} = update}, {store, tombstones} ->
        if room.version > Map.get(tombstones, room.id, -1),
          do: {client_apply(store, update), tombstones},
          else: {store, tombstones}
    end)
  end

  # A process that forwards every message of `user_id`'s inbox topic to the test, tagged with
  # the user, so one test can watch several inboxes.
  defp listen(user_id) do
    test = self()
    ref = make_ref()

    pid =
      spawn_link(fn ->
        :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.inbox_topic(user_id))
        send(test, {:listening, ref})
        forward(test, user_id)
      end)

    assert_receive {:listening, ^ref}
    pid
  end

  defp forward(test, user_id) do
    receive do
      {event, payload} -> send(test, {:inbox, user_id, event, payload})
    end

    forward(test, user_id)
  end

  defp assert_updated(user_id, reason, room_id) do
    assert_receive {:inbox, ^user_id, "inbox.updated",
                    %{reason: ^reason, room: %{id: ^room_id}} = payload}

    assert_schema(payload, "InboxUpdated")
    payload
  end
end
