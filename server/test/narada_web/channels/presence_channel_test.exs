defmodule NaradaWeb.PresenceChannelTest do
  use NaradaWeb.ChannelCase, async: false

  alias Narada.Chat
  alias NaradaWeb.UserSocket

  setup do
    on_exit(fn -> :sys.get_state(Narada.Presence.Dispatcher) end)

    viewer_id = Ecto.UUID.generate()
    peer_id = Ecto.UUID.generate()

    room = direct_room_fixture(viewer_id, peer_id)

    {:ok, viewer_socket} = connect(UserSocket, %{}, socket_params(viewer_id))

    %{
      room: room,
      viewer_id: viewer_id,
      peer_id: peer_id,
      viewer_socket: viewer_socket
    }
  end

  test "only the authenticated private topic can be joined", context do
    assert {:error, error} =
             subscribe_and_join(
               context.viewer_socket,
               "presence:#{context.peer_id}",
               join_payload()
             )

    assert %{"code" => "forbidden", "status" => 403} = wire(error)

    assert {:error, error} =
             subscribe_and_join(context.viewer_socket, "presence:user", join_payload())

    assert %{"code" => "forbidden"} = wire(error)
  end

  test "join validates activity and returns intent plus filtered offline state", context do
    stranger_id = Ecto.UUID.generate()

    assert {:error, activity_error} =
             subscribe_and_join(
               context.viewer_socket,
               "presence:#{context.viewer_id}",
               %{"activity" => "busy"}
             )

    assert %{"details" => %{"reason" => "invalid_activity"}} = wire(activity_error)

    payload =
      join_payload(%{
        "user_ids" => [context.peer_id, context.peer_id, stranger_id]
      })

    assert {:ok, reply, _socket} =
             subscribe_and_join(
               context.viewer_socket,
               "presence:#{context.viewer_id}",
               payload
             )

    assert %{intent: "online", version: 0} = reply
    assert %{status: "offline"} = reply.users[context.peer_id]
    refute Map.has_key?(reply.users, stranger_id)
  end

  test "query rejects invalid or oversized lists", context do
    peer_id = context.peer_id

    {:ok, _reply, socket} =
      subscribe_and_join(
        context.viewer_socket,
        "presence:#{context.viewer_id}",
        join_payload()
      )

    invalid_ref = push(socket, "query", %{"user_ids" => ["not-a-uuid"]})
    assert_reply invalid_ref, :error, invalid_error
    assert %{"details" => %{"reason" => "invalid_user_ids"}} = wire(invalid_error)

    too_many = Enum.map(1..81, fn _ -> Ecto.UUID.generate() end)
    too_many_ref = push(socket, "query", %{"user_ids" => too_many})
    assert_reply too_many_ref, :error, too_many_error
    assert %{"details" => %{"reason" => "too_many_user_ids"}} = wire(too_many_error)

    duplicate_ref = push(socket, "query", %{"user_ids" => List.duplicate(peer_id, 81)})
    assert_reply duplicate_ref, :ok, %{users: %{^peer_id => %{status: "offline"}}}
  end

  test "presence is shared through archived, hidden and frozen rooms", context do
    peer_id = context.peer_id

    {:ok, _reply, socket} =
      subscribe_and_join(
        context.viewer_socket,
        "presence:#{context.viewer_id}",
        join_payload()
      )

    assert {:ok, _} = Chat.set_archived(context.room.id, peer_id, true)
    assert {:ok, _} = Chat.set_archived(context.room.id, context.viewer_id, true)
    assert {:ok, _} = Chat.hide_room(context.room.id, peer_id)
    archived_ref = push(socket, "query", %{"user_ids" => [peer_id]})
    assert_reply archived_ref, :ok, %{users: %{^peer_id => %{status: "offline"}}}

    frozen_peer_id = Ecto.UUID.generate()

    frozen_room =
      room_fixture(%{kind: "group", frozen: true}, [
        %{user_id: context.viewer_id},
        %{user_id: frozen_peer_id}
      ])

    assert frozen_room.frozen
    frozen_ref = push(socket, "query", %{"user_ids" => [frozen_peer_id]})
    assert_reply frozen_ref, :ok, %{users: %{^frozen_peer_id => %{status: "offline"}}}

    assert Chat.presence_viewer_ids(frozen_peer_id) |> Enum.member?(context.viewer_id)
  end

  test "presence stops when the only shared room no longer has both members active", context do
    admin_id = Ecto.UUID.generate()
    member_id = Ecto.UUID.generate()
    group = group_room_fixture(admin_id, [member_id, context.viewer_id])

    assert member_id in Chat.presence_visible_user_ids(context.viewer_id, [member_id])
    assert context.viewer_id in Chat.presence_viewer_ids(member_id)

    assert {:ok, :removed} = Chat.remove_member_by_admin(group.id, member_id, "test")

    assert [] = Chat.presence_visible_user_ids(context.viewer_id, [member_id])
    refute context.viewer_id in Chat.presence_viewer_ids(member_id)
    refute member_id in Chat.presence_viewer_ids(context.viewer_id)
  end

  test "intent and activity setters reply explicitly and emit only effective updates", context do
    {:ok, _reply, viewer_socket} =
      subscribe_and_join(
        context.viewer_socket,
        "presence:#{context.viewer_id}",
        join_payload()
      )

    {:ok, peer_socket} = connect(UserSocket, %{}, socket_params(context.peer_id))

    {:ok, _reply, peer_socket} =
      subscribe_and_join(
        peer_socket,
        "presence:#{context.peer_id}",
        join_payload(%{"activity" => "idle"})
      )

    assert_push "presence.updated", %{user_id: peer_id, status: "idle"}, 5_000
    assert peer_id == context.peer_id
    refute_push "presence_diff", _payload, 100

    activity_ref = push(peer_socket, "activity:set", %{"activity" => "active"})
    assert_reply activity_ref, :ok, %{activity: "active", status: "online"}
    assert_push "presence.updated", %{user_id: ^peer_id, status: "online"}, 5_000

    intent_ref = push(peer_socket, "intent:set", %{"intent" => "dnd", "version" => 0})
    assert_reply intent_ref, :ok, %{intent: "dnd", version: 1, status: "dnd"}
    assert_push "presence.updated", %{user_id: ^peer_id, status: "dnd", version: 1}, 5_000

    conflict_ref = push(peer_socket, "intent:set", %{"intent" => "idle", "version" => 0})
    assert_reply conflict_ref, :error, conflict

    assert %{
             "code" => "version_conflict",
             "status" => 409,
             "details" => %{"intent" => "dnd", "intent_version" => 1}
           } = wire(conflict)

    invalid_ref = push(peer_socket, "activity:set", %{"activity" => "busy"})
    assert_reply invalid_ref, :error, activity_error
    assert %{"details" => %{"reason" => "invalid_activity"}} = wire(activity_error)

    assert viewer_socket.topic == "presence:#{context.viewer_id}"
  end

  test "aggregates activity across multiple devices", context do
    {:ok, _reply, _viewer_socket} =
      subscribe_and_join(
        context.viewer_socket,
        "presence:#{context.viewer_id}",
        join_payload()
      )

    {:ok, first_socket} = connect(UserSocket, %{}, socket_params(context.peer_id))

    {:ok, _reply, first_socket} =
      subscribe_and_join(
        first_socket,
        "presence:#{context.peer_id}",
        join_payload(%{"activity" => "idle"})
      )

    assert_push "presence.updated", %{user_id: peer_id, status: "idle"}, 5_000
    assert peer_id == context.peer_id

    {:ok, second_socket} = connect(UserSocket, %{}, socket_params(context.peer_id))

    {:ok, _reply, second_socket} =
      subscribe_and_join(
        second_socket,
        "presence:#{context.peer_id}",
        join_payload(%{"activity" => "active"})
      )

    assert_push "presence.updated", %{user_id: ^peer_id, status: "online"}, 5_000

    second_ref = push(second_socket, "activity:set", %{"activity" => "idle"})
    assert_reply second_ref, :ok, %{activity: "idle", status: "idle"}
    assert_push "presence.updated", %{user_id: ^peer_id, status: "idle"}, 5_000

    first_ref = push(first_socket, "activity:set", %{"activity" => "active"})
    assert_reply first_ref, :ok, %{activity: "active", status: "online"}
    assert_push "presence.updated", %{user_id: ^peer_id, status: "online"}, 5_000
  end

  test "a supplied device_id is ignored and the ticket's device is tracked", context do
    {:ok, _reply, socket} =
      subscribe_and_join(
        context.viewer_socket,
        "presence:#{context.viewer_id}",
        join_payload(%{"device_id" => "claimed-device"})
      )

    ticket_device = socket.assigns.device_id
    refute ticket_device == "claimed-device"
    :sys.get_state(socket.channel_pid)

    assert %{metas: [%{device_id: ^ticket_device}]} =
             NaradaWeb.Presence.list(Narada.Presence.device_topic())[context.viewer_id]
  end

  test "watch is ignored on join", context do
    assert {:ok, reply, _socket} =
             subscribe_and_join(
               context.viewer_socket,
               "presence:#{context.viewer_id}",
               join_payload(%{"watch" => [context.peer_id]})
             )

    assert reply.users == %{}
  end

  test "events with a wrong payload type and unknown events get invalid_request", context do
    {:ok, _reply, socket} =
      subscribe_and_join(
        context.viewer_socket,
        "presence:#{context.viewer_id}",
        join_payload()
      )

    ref = push(socket, "intent:set", %{"intent" => "dnd", "version" => "0"})
    assert_reply ref, :error, error
    assert %{"details" => %{"reason" => "invalid_version"}} = wire(error)

    ref = push(socket, "intent:set", %{"intent" => "busy", "version" => 0})
    assert_reply ref, :error, error
    assert %{"details" => %{"reason" => "invalid_intent"}} = wire(error)

    ref = push(socket, "no:such", %{})
    assert_reply ref, :error, error

    assert %{"code" => "invalid_request", "details" => %{"reason" => "unknown_event"}} =
             wire(error)

    ref = push(socket, "query", "nope")
    assert_reply ref, :error, error

    assert %{"code" => "invalid_request", "details" => %{"reason" => "invalid_payload"}} =
             wire(error)
  end

  test "event_classes puts every presence event in one class" do
    assert NaradaWeb.PresenceChannel.event_classes() ==
             %{"query" => :presence, "intent:set" => :presence, "activity:set" => :presence}
  end

  test "a limited presence event replies rate_limited", context do
    {:ok, _, socket} =
      subscribe_and_join(
        context.viewer_socket,
        "presence:#{context.viewer_id}",
        join_payload()
      )

    for _ <- 1..Narada.Limits.rate_limit(:presence),
        do: Narada.RateLimit.check(context.viewer_id, :presence)

    for {event, payload} <- [
          {"query", %{"user_ids" => []}},
          {"intent:set", %{"intent" => "online", "version" => 1}},
          {"activity:set", %{"activity" => "idle"}}
        ] do
      ref = push(socket, event, payload)
      assert_reply ref, :error, error
      assert %{"code" => "rate_limited", "details" => %{"retry_after" => _}} = wire(error)
    end
  end

  defp join_payload(overrides \\ %{}) do
    Map.merge(
      %{"activity" => "active", "user_ids" => []},
      overrides
    )
  end
end
