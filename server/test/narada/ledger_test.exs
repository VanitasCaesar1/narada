defmodule Narada.LedgerTest do
  use Narada.DataCase, async: false
  alias Narada.Chat.MessageParams
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat
  alias Narada.Chat.{ClientOperation, Message, Reaction, Room, RoomEvent, RoomMember}
  alias Narada.Ledger

  setup do
    sender_id = Ecto.UUID.generate()
    recipient_id = Ecto.UUID.generate()

    room = direct_room_fixture(sender_id, recipient_id)

    %{room: room, sender_id: sender_id, recipient_id: recipient_id}
  end

  describe "ordered creation" do
    test "allocates gap-free sequences and rolls the whole projection back", context do
      %{room: room, sender_id: sender_id} = context

      messages =
        Enum.map(1..4, fn index ->
          {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "message #{index}"})
          message
        end)

      assert messages |> Enum.map(& &1.sequence) |> Enum.sort() == [1, 2, 3, 4]
      assert Enum.all?(messages, &(&1.revision == 1 and &1.sequence == &1.last_event_sequence))
      assert Enum.all?(messages, &Regex.match?(~r/^[0-9a-f]{64}$/, &1.request_fingerprint))

      assert Repo.get!(Room, room.id).high_water_sequence == 4

      assert Repo.all(
               from(event in RoomEvent,
                 where: event.room_id == ^room.id,
                 order_by: event.sequence,
                 select: {event.sequence, event.type}
               )
             ) == Enum.map(1..4, &{&1, "message.created"})

      result =
        Ecto.Multi.new()
        |> Chat.message_multi(:message, room, sender_id, %Send{body: "must roll back"})
        |> Ecto.Multi.run(:forced, fn _repo, _changes -> {:error, :forced} end)
        |> Repo.transaction()

      assert {:error, :forced, :forced, _changes} = result
      assert Repo.get!(Room, room.id).high_water_sequence == 4
      refute Repo.get_by(Message, body: "must roll back")
      assert Repo.aggregate(from(e in RoomEvent, where: e.room_id == ^room.id), :count) == 4
    end

    test "replays the same operation and rejects a changed request", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context
      operation_id = Ecto.UUID.generate()

      attrs = %Send{body: "retry-safe", client_message_id: operation_id}
      assert {:ok, first} = Chat.send_message(room.id, sender_id, attrs)
      unread = Chat.get_member(room.id, recipient_id).unread_count

      assert {:ok, replay} = Chat.send_message(room.id, sender_id, attrs)
      assert replay.id == first.id
      assert Repo.get!(Room, room.id).high_water_sequence == 1
      assert Chat.get_member(room.id, recipient_id).unread_count == unread
      assert Repo.aggregate(ClientOperation, :count) == 1

      assert {:error, :operation_conflict} =
               Chat.send_message(room.id, sender_id, %Send{
                 body: "changed retry",
                 client_message_id: operation_id
               })
    end
  end

  describe "versioned mutations" do
    test "enforces revisions and keeps deletion terminal and redacted", context do
      %{room: room, sender_id: sender_id} = context
      {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "original"})
      edit_operation = Ecto.UUID.generate()

      assert {:ok, edited} =
               edit_message(message.id, sender_id, room.id, "edited",
                 revision: 1,
                 operation_id: edit_operation
               )

      assert %{body: "edited", revision: 2, last_event_sequence: 2} = edited

      assert {:ok, replay} =
               edit_message(message.id, sender_id, room.id, "edited",
                 revision: 1,
                 operation_id: edit_operation
               )

      assert replay.id == edited.id

      assert {:error, {:stale_revision, 2}} =
               edit_message(message.id, sender_id, room.id, "stale",
                 revision: 1,
                 operation_id: Ecto.UUID.generate()
               )

      assert {:ok, tombstone} =
               delete_message(message.id, sender_id, room.id, revision: 2)

      assert tombstone.revision == 3
      assert tombstone.last_event_sequence == 3
      assert is_nil(tombstone.body)
      assert tombstone.custom == %{}
      assert tombstone.deleted_at

      assert {:error, :message_deleted} =
               edit_message(message.id, sender_id, room.id, "restore",
                 revision: 3,
                 operation_id: Ecto.UUID.generate()
               )
    end

    test "explicit reaction add and remove are replay-safe desired-state operations", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context
      {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "react"})
      add_operation = Ecto.UUID.generate()

      assert {:ok, :added} =
               Chat.set_reaction(recipient_id, room.id, %MessageParams.Reaction{
                 operation_id: add_operation,
                 message_id: message.id,
                 emoji: "👍",
                 present: true
               })

      assert {:ok, :added} =
               Chat.set_reaction(recipient_id, room.id, %MessageParams.Reaction{
                 operation_id: add_operation,
                 message_id: message.id,
                 emoji: "👍",
                 present: true
               })

      assert Repo.aggregate(Reaction, :count) == 1
      assert Repo.get!(Room, room.id).high_water_sequence == 2

      assert {:error, :operation_conflict} =
               Chat.set_reaction(recipient_id, room.id, %MessageParams.Reaction{
                 operation_id: add_operation,
                 message_id: message.id,
                 emoji: "👍",
                 present: false
               })

      assert {:ok, :removed} =
               Chat.set_reaction(recipient_id, room.id, %MessageParams.Reaction{
                 operation_id: Ecto.UUID.generate(),
                 message_id: message.id,
                 emoji: "👍",
                 present: false
               })

      refute Repo.get_by(Reaction,
               message_id: message.id,
               user_id: recipient_id,
               emoji: "👍"
             )

      assert Repo.get!(Message, message.id).last_event_sequence == 3
    end
  end

  describe "read cursors and replay" do
    test "keeps the read cursor monotonic while a newer message commits", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context
      {:ok, first} = Chat.send_message(room.id, sender_id, %Send{body: "first"})

      assert {:ok, newer} = Chat.send_message(room.id, sender_id, %Send{body: "newer"})
      assert {:ok, _receipt} = Chat.mark_read(first.id, recipient_id, room.id)

      member = Chat.get_member(room.id, recipient_id)
      assert member.last_read_sequence == first.sequence
      assert member.unread_count == 1

      assert {:ok, _receipt} = Chat.mark_read(first.id, recipient_id, room.id)
      assert Chat.get_member(room.id, recipient_id).last_read_sequence == first.sequence

      assert {:ok, _receipt} = Chat.mark_read(newer.id, recipient_id, room.id)
      assert %{last_read_sequence: 2, unread_count: 0} = Chat.get_member(room.id, recipient_id)
    end

    test "paginates history and replay and reports floor and cursor errors", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context

      for body <- ~w(one two three), do: Chat.send_message(room.id, sender_id, %Send{body: body})

      assert {:ok, first_page} = Ledger.history(room.id, recipient_id, after: 0, limit: 2)
      assert Enum.map(first_page.data, & &1.sequence) == [1, 2]
      assert first_page.next_after_sequence == 2
      assert first_page.has_more

      assert {:ok, second_page} =
               Ledger.history(room.id, recipient_id,
                 after: first_page.next_after_sequence,
                 limit: 2
               )

      assert Enum.map(second_page.data, & &1.sequence) == [3]
      refute second_page.has_more
      assert {:error, {:after_high_water, 3}} = Ledger.history(room.id, recipient_id, after: 4)

      assert {:ok, replay_page} = Ledger.replay(room.id, recipient_id, 0, limit: 2)
      assert Enum.map(replay_page.data, & &1.sequence) == [1, 2]
      assert replay_page.next_after_sequence == 2
      assert replay_page.has_more

      member = Chat.get_member(room.id, recipient_id)

      {:ok, _member} =
        member |> RoomMember.changeset(%{history_start_sequence: 2}) |> Repo.update()

      assert {:error, {:history_floor, 2}} = Ledger.history(room.id, recipient_id, before: 1)

      room = Repo.get!(Room, room.id)
      {:ok, _room} = room |> Room.changeset(%{event_floor_sequence: 2}) |> Repo.update()
      assert {:error, {:event_floor, 2}} = Ledger.replay(room.id, recipient_id, 0)
    end
  end

  describe "log and page cursors" do
    test "replay whose newest events are hidden reaches high water with has_more false",
         context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context
      {:ok, _keep} = Chat.send_message(room.id, sender_id, %Send{body: "keep"})
      {:ok, hidden_one} = Chat.send_message(room.id, sender_id, %Send{body: "hidden one"})
      {:ok, hidden_two} = Chat.send_message(room.id, sender_id, %Send{body: "hidden two"})

      for message <- [hidden_one, hidden_two],
          do: Chat.hide_message(message.id, recipient_id, room.id)

      assert {:ok, page} = Ledger.replay(room.id, recipient_id, 0, limit: 10)
      assert Enum.map(page.data, & &1.sequence) == [1]
      refute page.has_more
      assert page.next_after_sequence == 3
      assert page.high_water_sequence == 3

      assert {:ok, empty} = Ledger.replay(room.id, recipient_id, 1)
      assert empty.data == []
      assert empty.next_after_sequence == 3
    end

    test "replay with more pages keeps the last returned sequence", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context
      for body <- ~w(one two three), do: Chat.send_message(room.id, sender_id, %Send{body: body})

      assert {:ok, first} = Ledger.replay(room.id, recipient_id, 0, limit: 1)
      assert first.has_more
      assert first.next_after_sequence == 1

      assert {:ok, last} =
               Ledger.replay(room.id, recipient_id, first.next_after_sequence, limit: 5)

      refute last.has_more
      assert last.next_after_sequence == 3
    end

    test "a history after-page whose remaining messages are hidden reaches high water",
         context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context
      {:ok, _keep} = Chat.send_message(room.id, sender_id, %Send{body: "keep"})
      {:ok, hidden} = Chat.send_message(room.id, sender_id, %Send{body: "hidden"})
      {:ok, _} = Chat.hide_message(hidden.id, recipient_id, room.id)

      assert {:ok, page} = Ledger.history(room.id, recipient_id, after: 1, limit: 5)
      assert page.data == []
      refute page.has_more
      assert page.next_after_sequence == 2
      assert page.next_before_sequence == nil
    end

    test "history sets only the cursor of its direction", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context

      for body <- ~w(one two three four),
          do: Chat.send_message(room.id, sender_id, %Send{body: body})

      assert {:ok, before_page} = Ledger.history(room.id, recipient_id, limit: 2)
      assert Enum.map(before_page.data, & &1.sequence) == [3, 4]
      assert before_page.has_more
      assert before_page.next_before_sequence == 3
      assert before_page.next_after_sequence == nil

      assert {:ok, oldest} = Ledger.history(room.id, recipient_id, before: 3, limit: 5)
      refute oldest.has_more
      assert oldest.next_before_sequence == nil
      assert oldest.next_after_sequence == nil

      assert {:ok, after_page} = Ledger.history(room.id, recipient_id, after: 0, limit: 2)
      assert after_page.has_more
      assert after_page.next_after_sequence == 2
      assert after_page.next_before_sequence == nil

      assert {:ok, end_page} = Ledger.history(room.id, recipient_id, after: 2, limit: 5)
      refute end_page.has_more
      assert end_page.next_after_sequence == 4

      assert {:ok, around} = Ledger.history(room.id, recipient_id, around: 3, limit: 2)
      refute around.has_more
      assert around.next_before_sequence == nil
      assert around.next_after_sequence == nil
    end
  end

  describe "redaction and hides in replay" do
    test "edit and delete remove earlier bodies from the stored events", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context

      {:ok, message} =
        Chat.send_message(room.id, sender_id, %Send{body: "original", custom: %{"k" => "secret"}})

      {:ok, edited} = edit_message(message.id, sender_id, room.id, "second")

      {:ok, %{data: events}} = Ledger.replay(room.id, recipient_id, 0)
      [created, edit_event] = events
      assert created.payload["body"] == nil
      assert created.payload["custom"] == %{}
      assert edit_event.payload["body"] == "second"

      {:ok, _} = delete_message(message.id, sender_id, room.id, revision: edited.revision)

      {:ok, %{data: events}} = Ledger.replay(room.id, recipient_id, 0)
      assert length(events) == 3
      assert Enum.all?(events, &(&1.payload["body"] == nil))
      refute inspect(events) =~ "original"
      refute inspect(events) =~ "second"
      refute inspect(events) =~ "secret"
    end

    test "a hidden message is not replayed to the hider but is to others", context do
      %{room: room, sender_id: sender_id, recipient_id: recipient_id} = context
      {:ok, keep} = Chat.send_message(room.id, sender_id, %Send{body: "keep"})
      {:ok, hidden} = Chat.send_message(room.id, sender_id, %Send{body: "hidden"})

      assert {:ok, _} = Chat.hide_message(hidden.id, recipient_id, room.id)

      {:ok, mine} = Ledger.replay(room.id, recipient_id, 0)
      assert Enum.map(mine.data, & &1.message_id) == [keep.id]

      {:ok, theirs} = Ledger.replay(room.id, sender_id, 0)
      assert Enum.map(theirs.data, & &1.message_id) == [keep.id, hidden.id]
    end
  end

  describe "delivery and migration support" do
    test "publishes canonical and legacy events in order", context do
      %{room: room, sender_id: sender_id} = context
      :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.topic(room.id))

      assert {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "publish"})

      assert_receive {"room.event",
                      %{sequence: 1, type: "message.created", message_id: message_id}}

      assert message_id == message.id
      assert_receive {"message.new", %{id: ^message_id, sequence: 1, revision: 1}}

      assert {:ok, 0} = Ledger.dispatch(room.id)
      refute_receive {"room.event", %{message_id: ^message_id}}, 100
      refute_receive {"message.new", %{id: ^message_id}}, 100

      Repo.update_all(
        from(event in RoomEvent, where: event.room_id == ^room.id),
        set: [dispatched_at: nil]
      )

      assert {:ok, 1} = Ledger.dispatch(room.id)
      assert_receive {"room.event", %{sequence: 1, message_id: ^message_id}}
      assert_receive {"message.new", %{id: ^message_id}}
    end

    test "verification reports no violations after a send", context do
      %{room: room, sender_id: sender_id} = context

      {:ok, _message} = Chat.send_message(room.id, sender_id, %Send{body: "verified"})

      assert :ok = Ledger.Verify.verify()
    end
  end
end
