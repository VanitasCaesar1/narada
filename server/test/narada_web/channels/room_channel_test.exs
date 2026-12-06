defmodule NaradaWeb.RoomChannelTest do
  use NaradaWeb.ChannelCase, async: false
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat
  alias Narada.Chat.{Message, MessageHide, Reaction}
  alias Narada.Repo
  alias NaradaWeb.UserSocket

  setup do
    u1 = Ecto.UUID.generate()
    u2 = Ecto.UUID.generate()

    room =
      room_fixture(%{kind: "direct"}, [
        %{user_id: u1, role: "member"},
        %{user_id: u2, role: "member"}
      ])

    %{room: room, u1: u1, u2: u2}
  end

  test "bad ticket refuses connect" do
    assert :error = connect(UserSocket, %{}, connect_info: %{auth_token: "bad"})
  end

  test "non-member refuse join", %{room: room} do
    stranger = Ecto.UUID.generate()
    {:ok, socket} = connect(UserSocket, %{}, socket_params(stranger))

    assert {:error, error} = subscribe_and_join(socket, "room:#{room.id}", %{})
    assert %{"code" => "room_not_found", "status" => 404, "details" => %{}} = wire(error)
  end

  test "a topic that is not a room id is room_not_found" do
    {:ok, socket} = connect(UserSocket, %{}, socket_params(Ecto.UUID.generate()))
    assert {:error, error} = subscribe_and_join(socket, "room:dm-key", %{})
    assert %{"code" => "room_not_found"} = wire(error)
  end

  test "join returns v1 ledger high-water, floor, and read metadata", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))

    assert {:ok, metadata, _socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
    assert_schema(metadata, "RoomJoinReply")

    assert %{kind: "direct", policy: policy} = metadata
    assert policy.frozen == false
    assert policy.send_blocked == false
    assert policy.permissions["send"] == true
    assert policy.permissions["leave"] == false

    assert Map.drop(metadata, [:kind, :policy]) == %{
             protocol_version: 1,
             room_id: room.id,
             high_water_sequence: 0,
             event_floor_sequence: 1,
             joined_sequence: 0,
             membership_generation: 1,
             history_start_sequence: 1,
             last_read_sequence: 0,
             read_watermarks:
               Enum.sort_by(
                 [
                   %{room_id: room.id, user_id: u1, last_read_sequence: 0},
                   %{room_id: room.id, user_id: u2, last_read_sequence: 0}
                 ],
                 & &1.user_id
               ),
             unread_count: 0
           }
  end

  test "send broadcasts to other socket; delivered/read", %{room: room, u1: u1, u2: u2} do
    {:ok, s1} = connect(UserSocket, %{}, socket_params(u1))
    {:ok, _, s1} = subscribe_and_join(s1, "room:#{room.id}", %{})

    {:ok, s2} = connect(UserSocket, %{}, socket_params(u2))
    {:ok, _, s2} = subscribe_and_join(s2, "room:#{room.id}", %{})

    # Presence pushes/broadcasts land in the test mailbox and race assert_reply.
    flush_presence()

    client_message_id = Ecto.UUID.generate()

    ref =
      push(s1, "message:send", %{
        "body" => "hello-ch",
        "client_message_id" => client_message_id
      })

    assert_reply ref,
                 :ok,
                 %{
                   id: msg_id,
                   room_id: room_id,
                   body: "hello-ch",
                   type: "text",
                   client_message_id: ^client_message_id,
                   reactions: [],
                   receipts: [],
                   created_at: created_at
                 } = reply,
                 5_000

    assert room_id == room.id
    assert_schema(reply, "Message")
    assert created_at =~ ~r/\.\d{6}Z\z/

    # Both joined sockets belong to this test process, so the event arrives once per channel.
    for _ <- 1..2 do
      assert_push "room.event",
                  %{
                    type: "message.created",
                    message_id: ^msg_id,
                    payload: %{"body" => "hello-ch"}
                  },
                  5_000
    end

    # A ledger change reaches the channel as `room.event` only.
    refute_push "message.new", _, 100

    unread = Chat.get_member(room.id, u2).unread_count

    duplicate_ref =
      push(s1, "message:send", %{"body" => "hello-ch", "client_message_id" => client_message_id})

    assert_reply duplicate_ref, :ok, %{id: ^msg_id, client_message_id: ^client_message_id}, 5_000
    refute_push "room.event", %{message_id: ^msg_id}, 200
    assert Chat.get_member(room.id, u2).unread_count == unread

    ref2 = push(s2, "receipt:delivered", %{"message_id" => msg_id})
    assert_reply ref2, :ok, %{}, 5_000
    ref3 = push(s2, "receipt:read", %{"message_id" => msg_id})
    assert_reply ref3, :ok, %{message_id: ^msg_id, read: true} = read_state, 5_000
    assert_schema(read_state, "ReadState")
    assert_push "receipt.read", %{user_id: ^u2, last_read_sequence: 1} = watermark, 5_000
    assert_schema(watermark, "Watermark")
    assert Chat.get_member(room.id, u2).unread_count == 0
  end

  test "message:send attaches in one call and the live event carries the files", %{
    room: room,
    u1: u1
  } do
    first = verified_upload!(room.id, u1, filename: "first.pdf")
    second = verified_upload!(room.id, u1, filename: "second.pdf")

    {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))
    {:ok, _, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
    flush_presence()

    ref =
      push(
        socket,
        "message:send",
        Map.put(send_body("two files"), "attachments", [second.id, first.id])
      )

    assert_reply ref, :ok, %{id: message_id, attachments: attachments} = reply, 5_000
    assert_schema(reply, "Message")
    assert Enum.map(attachments, & &1.filename) == ["second.pdf", "first.pdf"]

    assert_push "room.event",
                %{type: "message.created", message_id: ^message_id, payload: payload},
                5_000

    assert Enum.map(payload["attachments"], & &1["filename"]) == ["second.pdf", "first.pdf"]
    refute_push "room.event", %{type: "attachment.attached"}, 100

    for {attachments, reason} <- [
          {for(_ <- 1..11, do: Ecto.UUID.generate()), "too_many_attachments"},
          {["x"], "invalid_upload_ids"}
        ] do
      ref = push(socket, "message:send", Map.put(send_body("x"), "attachments", attachments))
      assert_reply ref, :error, error, 5_000
      assert %{"code" => "invalid_request", "details" => %{"reason" => ^reason}} = wire(error)
    end

    ref =
      push(socket, "message:send", Map.put(send_body("x"), "attachments", [Ecto.UUID.generate()]))

    assert_reply ref, :error, error, 5_000
    assert %{"code" => "upload_invalid_state"} = wire(error)
  end

  test "joined room binds reply and every message mutation to that room", %{u1: u1, u2: u2} do
    {:ok, joined_room} = direct_room("joined", u1, u2)
    {:ok, other_room} = direct_room("other", u1, u2)
    {:ok, target} = Chat.send_message(other_room.id, u1, %Send{body: "must stay unchanged"})

    {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))
    {:ok, _, socket} = subscribe_and_join(socket, "room:#{joined_room.id}", %{})
    flush_presence()

    reply_ref =
      push(socket, "message:send", %{
        "body" => "cross-room reply",
        "reply_to_id" => target.id,
        "client_message_id" => Ecto.UUID.generate()
      })

    assert_reply reply_ref, :error, reply_error, 5_000

    assert %{"code" => "invalid_request", "details" => %{"reason" => "invalid_reply"}} =
             wire(reply_error)

    commands = [
      {"message:edit", Map.merge(%{"message_id" => target.id, "body" => "changed"}, op())},
      {"message:delete", Map.merge(%{"message_id" => target.id}, op())},
      {"message:hide", %{"message_id" => target.id}},
      {"reaction:set",
       Map.merge(%{"message_id" => target.id, "emoji" => "👍", "present" => true}, op())}
    ]

    Enum.each(commands, fn {event, payload} ->
      ref = push(socket, event, payload)
      assert_reply ref, :error, error, 5_000
      assert %{"code" => "message_not_found", "status" => 404} = wire(error)
    end)

    unchanged = Repo.get!(Message, target.id)
    assert unchanged.body == "must stay unchanged"
    assert is_nil(unchanged.deleted_at)
    refute Repo.get_by(MessageHide, message_id: target.id, user_id: u1)
    refute Repo.get_by(Reaction, message_id: target.id, user_id: u1)

    valid_ref = push(socket, "message:send", send_body("channel still alive"))
    assert_reply valid_ref, :ok, %{room_id: room_id}, 5_000
    assert room_id == joined_room.id
  end

  test "malformed commands return stable errors without terminating the channel", %{
    room: room,
    u1: u1
  } do
    {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))
    {:ok, _, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
    flush_presence()

    commands = [
      {"message:send", [], "invalid_request", "invalid_payload"},
      {"message:edit", %{"message_id" => "bad"}, "message_not_found", nil},
      {"message:delete", %{"message_id" => "bad"}, "message_not_found", nil},
      {"message:hide", %{"message_id" => "bad"}, "message_not_found", nil},
      {"reaction:set", %{"message_id" => "bad"}, "message_not_found", nil},
      {"reaction:toggle", %{"message_id" => "bad", "emoji" => "👍"}, "invalid_request",
       "unknown_event"},
      {"receipt:delivered", %{"message_id" => "bad"}, "message_not_found", nil},
      {"receipt:read", %{}, "message_not_found", nil},
      {"typing", %{"typing" => "yes"}, "invalid_request", "invalid_payload"},
      {"unknown:command", %{}, "invalid_request", "unknown_event"}
    ]

    Enum.each(commands, fn {event, payload, code, reason} ->
      ref = push(socket, event, payload)
      assert_reply ref, :error, error, 5_000
      assert %{"code" => ^code, "details" => details} = wire(error)
      assert details["reason"] == reason
    end)

    valid_ref = push(socket, "message:send", send_body("still connected"))
    assert_reply valid_ref, :ok, %{body: "still connected"}, 5_000
  end

  test "removed group member receives removal event and channel stops", %{u1: u1, u2: u2} do
    room = group_room_fixture(u1, [u2])

    {:ok, socket} = connect(UserSocket, %{}, socket_params(u2))
    {:ok, _, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
    flush_presence()

    monitor = Process.monitor(socket.channel_pid)
    assert {:ok, _} = Chat.remove_member(room.id, u1, u2)
    assert_push "room.event", %{type: "membership.left", payload: %{"user_id" => ^u2}}, 5_000
    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 5_000
  end

  test "admin removal stops only that room's channel and leaves the socket and other rooms", %{
    u1: u1,
    u2: u2
  } do
    room = group_room_fixture(u1, [u2])
    other = group_room_fixture(u1, [u2])
    member_id = user_id_fixture()
    assert {:ok, _} = Chat.ensure_member(room, %{user_id: member_id, role: "member"})
    assert {:ok, _} = Chat.ensure_member(other, %{user_id: member_id, role: "member"})

    {:ok, base} = connect(UserSocket, %{}, socket_params(member_id))
    {:ok, _, socket} = subscribe_and_join(base, "room:#{room.id}", %{})
    {:ok, _, other_socket} = subscribe_and_join(base, "room:#{other.id}", %{})
    flush_presence()
    monitor = Process.monitor(socket.channel_pid)
    other_monitor = Process.monitor(other_socket.channel_pid)

    assert {:ok, :removed} =
             Chat.remove_member_by_admin(room.id, member_id, "removed by admin")

    assert_push "room.event",
                %{
                  type: "membership.left",
                  payload: %{
                    "user_id" => ^member_id,
                    "cause" => "removed_by_host",
                    "reason" => "removed by admin"
                  }
                },
                5_000

    assert_receive {:DOWN, ^monitor, :process, _, :normal}, 5_000
    refute_receive {:DOWN, ^other_monitor, :process, _, _}, 200

    ref = push(other_socket, "message:send", send_body("still connected"))
    assert_reply ref, :ok, %{body: "still connected"}, 5_000
    refute Chat.member?(room.id, member_id)
    assert Chat.member?(other.id, member_id)
  end

  describe "policy refusals" do
    setup %{room: room, u1: u1, u2: u2} do
      {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "before"})
      {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))
      {:ok, _, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
      flush_presence()
      %{socket: socket, message: message, peer: u2}
    end

    test "a frozen room answers every write with room_frozen", %{
      socket: socket,
      room: room,
      message: message
    } do
      freeze_room!(room)

      for {s, event, payload} <- all_writes(socket, message),
          do: assert_reason(s, event, payload, "room_frozen")
    end

    test "a blocked member gets send_blocked", %{
      socket: socket,
      room: room,
      u1: u1,
      message: message
    } do
      room.id
      |> Chat.get_member(u1)
      |> Narada.Chat.RoomMember.changeset(%{send_blocked: true})
      |> Repo.update!()

      for {s, event, payload} <- all_writes(socket, message),
          do: assert_reason(s, event, payload, "send_blocked")
    end

    test "a room past send_until gets send_window_closed", %{
      socket: socket,
      room: room,
      message: message
    } do
      past = DateTime.add(DateTime.utc_now(), -60, :second)
      room |> Ecto.Changeset.change(send_until: past) |> Repo.update!()

      for {s, event, payload} <- all_writes(socket, message),
          do: assert_reason(s, event, payload, "send_window_closed")
    end

    test "a permission the profile lacks gets not_permitted", %{socket: socket, message: message} do
      previous = Application.get_env(:narada, Narada.Policy)

      Application.put_env(:narada, Narada.Policy,
        overrides: %{
          "direct" => %{
            "member" => %{
              "send" => false,
              "edit_own" => false,
              "delete_own" => false,
              "hide_message" => false,
              "react" => false
            }
          }
        }
      )

      on_exit(fn ->
        if previous,
          do: Application.put_env(:narada, Narada.Policy, previous),
          else: Application.delete_env(:narada, Narada.Policy)
      end)

      for {s, event, payload} <-
            all_writes(socket, message) ++
              [{socket, "message:hide", %{"message_id" => message.id}}],
          do: assert_reason(s, event, payload, "not_permitted")
    end
  end

  defp send_body(body), do: %{"body" => body, "client_message_id" => Ecto.UUID.generate()}

  defp op, do: %{"expected_revision" => 1, "operation_id" => Ecto.UUID.generate()}

  defp assert_reason(socket, event, payload, code) do
    ref = push(socket, event, payload)
    assert_reply ref, :error, error, 5_000
    assert %{"code" => ^code, "status" => 403} = wire(error)
  end

  defp all_writes(socket, message) do
    [
      {"message:send", send_body("x")},
      {"message:edit", Map.merge(%{"message_id" => message.id, "body" => "y"}, op())},
      {"message:delete", Map.merge(%{"message_id" => message.id}, op())},
      {"reaction:set",
       Map.merge(%{"message_id" => message.id, "emoji" => "👍", "present" => true}, op())}
    ]
    |> Enum.map(fn {event, payload} -> {socket, event, payload} end)
  end

  defp flush_presence do
    receive do
      %Phoenix.Socket.Message{event: "presence_" <> _} -> flush_presence()
      %Phoenix.Socket.Broadcast{event: "presence_" <> _} -> flush_presence()
    after
      100 -> :ok
    end
  end

  describe "rate limits" do
    defp exhaust(user_id, class) do
      for _ <- 1..Narada.Limits.rate_limit(class), do: Narada.RateLimit.check(user_id, class)
    end

    setup %{room: room, u1: u1} do
      {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))
      {:ok, _, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
      {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "hi"})
      %{socket: socket, message_id: message.id}
    end

    test "event_classes maps every room event to a class" do
      assert NaradaWeb.RoomChannel.event_classes() == %{
               "message:send" => :send,
               "reaction:set" => :reaction,
               "typing" => :typing,
               "message:edit" => :write,
               "message:delete" => :write,
               "message:hide" => :write,
               "receipt:read" => :receipt,
               "receipt:delivered" => :receipt
             }
    end

    test "a limited write event replies rate_limited", ctx do
      exhaust(ctx.u1, :write)

      for event <- ["message:edit", "message:delete", "message:hide"] do
        ref = push(ctx.socket, event, %{"message_id" => ctx.message_id})
        assert_reply ref, :error, error
        assert %{"code" => "rate_limited", "details" => %{"retry_after" => _}} = wire(error)
      end
    end

    test "a limited read receipt replies rate_limited", ctx do
      exhaust(ctx.u1, :receipt)
      ref = push(ctx.socket, "receipt:read", %{"message_id" => ctx.message_id})
      assert_reply ref, :error, error
      assert %{"code" => "rate_limited"} = wire(error)
    end

    test "a limited delivered receipt and a limited typing are dropped silently", ctx do
      exhaust(ctx.u1, :receipt)
      exhaust(ctx.u1, :typing)

      ref = push(ctx.socket, "receipt:delivered", %{"message_id" => ctx.message_id})
      assert_reply ref, :ok, %{}

      ref = push(ctx.socket, "typing", %{"typing" => true})
      assert_reply ref, :ok, %{}
    end

    test "send and reaction are still limited", ctx do
      exhaust(ctx.u1, :send)
      exhaust(ctx.u1, :reaction)

      ref = push(ctx.socket, "message:send", send_body("x"))
      assert_reply ref, :error, error
      assert %{"code" => "rate_limited"} = wire(error)

      ref =
        push(ctx.socket, "reaction:set", %{
          "message_id" => ctx.message_id,
          "emoji" => "👍",
          "present" => true,
          "operation_id" => Ecto.UUID.generate()
        })

      assert_reply ref, :error, error
      assert %{"code" => "rate_limited"} = wire(error)
    end

    test "events in an unlimited class still run", ctx do
      exhaust(ctx.u1, :send)
      ref = push(ctx.socket, "receipt:read", %{"message_id" => ctx.message_id})
      assert_reply ref, :ok, %{}
    end
  end

  defp direct_room(label, u1, u2) do
    {:ok, direct_room_fixture(u1, u2, %{external_key: "dm-#{label}-#{Ecto.UUID.generate()}"})}
  end
end
