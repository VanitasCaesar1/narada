defmodule Narada.MessageRulesTest do
  @moduledoc """
  The message rules of the client API: silent sends, the check order of edit and delete, the
  idempotency of every message operation and the pinned fingerprint bytes.
  """
  use Narada.DataCase, async: false
  use Oban.Testing, repo: Narada.Repo

  alias Narada.{Accounts, Chat, Ledger}

  alias Narada.Chat.{
    ClientOperation,
    Message,
    MessageNotificationWorker,
    MessageParams,
    RoomEvent
  }

  alias Narada.Chat.MessageParams.{Delete, Edit, Reaction, Send}

  @message_id "11111111-1111-4111-8111-111111111111"
  @reply_id "22222222-2222-4222-8222-222222222222"

  setup do
    u1 = Ecto.UUID.generate()
    u2 = Ecto.UUID.generate()
    %{u1: u1, u2: u2, room: direct_room_fixture(u1, u2)}
  end

  # A later version of `Send` with one more defaulted field.
  defmodule FutureSend do
    defstruct [:body, type: "text", custom: %{}, silent: false, pinned: false]

    def fingerprint_input(params),
      do: MessageParams.compact(params, [:body, :type, :custom, :silent, :pinned])
  end

  describe "fingerprint_input" do
    test "lists the keys that differ from their default and never an operation id" do
      assert MessageParams.fingerprint_input(%Send{client_message_id: "a", body: "x"}) == %{
               "body" => "x"
             }

      assert MessageParams.fingerprint_input(%Send{
               body: "x",
               type: "text",
               custom: %{},
               silent: false
             }) == MessageParams.fingerprint_input(%Send{body: "x"})

      assert MessageParams.fingerprint_input(%Send{silent: true, type: "custom"}) == %{
               "silent" => true,
               "type" => "custom"
             }

      assert MessageParams.fingerprint_input(%Reaction{
               operation_id: "a",
               message_id: @message_id,
               emoji: "x",
               present: false
             }) == %{"message_id" => @message_id, "emoji" => "x", "present" => false}
    end

    test "golden vectors are stable bytes, whatever the key order" do
      fingerprint = &Ledger.fingerprint(MessageParams.fingerprint_input(&1))

      assert fingerprint.(%Send{body: "hello"}) ==
               "1da63ae1d1c64f4549cece58555b23ef253aa7bb2c5ca6c48c12918863cff51a"

      full = %Send{
        body: "hi",
        type: "custom",
        custom: %{"b" => [true, nil], "a" => 1},
        silent: true,
        reply_to_id: @reply_id
      }

      assert fingerprint.(full) ==
               "1ccb5272d1e976e705721ba1462a9da747aa9dcc74e7a1e894aa35a1039acd65"

      assert fingerprint.(%Send{body: "hello", attachments: [@message_id, @reply_id]}) ==
               "5301c7cd652bafc69f69fb22f867bab5727d258a969eb33ef43a40e1969e15f8"

      refute fingerprint.(%Send{body: "hello", attachments: [@message_id, @reply_id]}) ==
               fingerprint.(%Send{body: "hello", attachments: [@reply_id, @message_id]})

      assert fingerprint.(%Send{type: "image"}) ==
               "65d875da764988977185e976395086245747aa820a91fa8c4d914af30ee3ddcd"

      assert fingerprint.(%Edit{message_id: @message_id, expected_revision: 2, body: "x"}) ==
               "e8fb9237a5c33cc00c769db1e08a5243662ca4189e6731612829ae4db128c225"

      assert fingerprint.(%Delete{message_id: @message_id, expected_revision: 3}) ==
               "9e1687bf7f8868bcc05e859a2912da0d46d1d9d0a8cbbefe439aff818bb6ad90"

      assert fingerprint.(%Reaction{message_id: @message_id, emoji: ":+1:", present: false}) ==
               "b64c8042725b85152b77eaa6dbab9dc86e411fd96eb080f58f6973e3c43206ab"

      keys = ~w(a b c d e f g)
      forward = Map.new(keys, &{&1, 1})
      backward = keys |> Enum.reverse() |> Map.new(&{&1, 1})
      assert Ledger.fingerprint(forward) == Ledger.fingerprint(backward)
    end

    test "a field added later with a default leaves the v0.1.0 vectors unchanged" do
      assert FutureSend.fingerprint_input(%FutureSend{body: "hello"}) ==
               MessageParams.fingerprint_input(%Send{body: "hello"})

      assert FutureSend.fingerprint_input(%FutureSend{body: "hello", pinned: true}) ==
               %{"body" => "hello", "pinned" => true}
    end
  end

  describe "silent sends" do
    setup do
      previous = Application.get_env(:narada, :push_adapter)
      Application.put_env(:narada, :push_adapter, Narada.PushStub)

      on_exit(fn ->
        if previous,
          do: Application.put_env(:narada, :push_adapter, previous),
          else: Application.delete_env(:narada, :push_adapter)
      end)
    end

    test "add no unread, no push and no un-hide, and the sender can edit", ctx do
      %{room: room, u1: u1, u2: u2} = ctx
      {:ok, _} = Chat.hide_room(room.id, u2)
      unread = Chat.get_member(room.id, u2).unread_count

      assert {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "quiet", silent: true})
      assert message.silent

      member = Chat.get_member(room.id, u2)
      assert member.unread_count == unread
      assert member.hidden_at
      assert all_enqueued(worker: MessageNotificationWorker) == []

      assert {:ok, edited} = edit_message(message.id, u1, room.id, "still quiet")
      assert edited.body == "still quiet"
    end

    test "a loud send still counts, notifies and un-hides", ctx do
      %{room: room, u1: u1, u2: u2} = ctx
      {:ok, _} = Chat.hide_room(room.id, u2)

      assert {:ok, _message} = Chat.send_message(room.id, u1, %Send{body: "loud"})

      member = Chat.get_member(room.id, u2)
      assert member.unread_count == 1
      assert is_nil(member.hidden_at)
      assert [_job] = all_enqueued(worker: MessageNotificationWorker)
    end

    test "a client cannot send type system", %{room: room, u1: u1} do
      assert {:error, :reserved_type} =
               Chat.send_message(room.id, u1, %Send{body: "x", type: "system"})
    end
  end

  describe "system messages and ownership" do
    test "a system message is immutable even for the member who reads it", ctx do
      %{room: room, u1: u1} = ctx

      {:ok, system, :created} =
        Chat.send_server_message(room, Accounts.system_user_id(), %Send{
          body: "notice",
          type: "system",
          client_message_id: Ecto.UUID.generate()
        })

      assert {:error, :system_message} = edit_message(system.id, u1, room.id, "mine now")
      assert {:error, :system_message} = delete_message(system.id, u1, room.id)
    end

    test "an admin-posted member message belongs to that member", ctx do
      %{room: room, u1: u1, u2: u2} = ctx

      for silent <- [false, true] do
        {:ok, posted, :created} =
          Chat.send_server_message(room, u1, %Send{
            body: "on behalf",
            type: "text",
            silent: silent,
            client_message_id: Ecto.UUID.generate()
          })

        assert {:error, :forbidden} = edit_message(posted.id, u2, room.id, "hijack")
        assert {:ok, edited} = edit_message(posted.id, u1, room.id, "mine")
        assert edited.body == "mine"
        assert {:ok, %{deleted_at: %DateTime{}}} = delete_message(posted.id, u1, room.id)
      end
    end
  end

  describe "check order of edit and delete" do
    test "ownership comes before the deleted check, the deleted check before policy", ctx do
      %{room: room, u1: u1, u2: u2} = ctx
      {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "mine"})
      {:ok, _} = delete_message(message.id, u1, room.id)

      assert {:error, :forbidden} = edit_message(message.id, u2, room.id, "x")
      assert {:error, :forbidden} = delete_message(message.id, u2, room.id)
      assert {:error, :message_deleted} = edit_message(message.id, u1, room.id, "x")

      freeze_room!(room)
      assert {:error, :message_deleted} = edit_message(message.id, u1, room.id, "x")
      assert {:error, :message_deleted} = delete_message(message.id, u1, room.id)
    end

    test "a live message in a frozen room is room_frozen, then the revision", ctx do
      %{room: room, u1: u1} = ctx
      {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "mine"})

      assert {:error, {:stale_revision, 1}} =
               edit_message(message.id, u1, room.id, "x", revision: 9)

      freeze_room!(room)
      assert {:error, :room_frozen} = edit_message(message.id, u1, room.id, "x", revision: 9)
    end

    test "a replay after a freeze returns the first result", ctx do
      %{room: room, u1: u1} = ctx
      {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "mine"})
      edit_op = Ecto.UUID.generate()
      delete_op = Ecto.UUID.generate()

      assert {:ok, edited} = edit_message(message.id, u1, room.id, "v2", operation_id: edit_op)

      assert {:ok, deleted} =
               delete_message(message.id, u1, room.id, operation_id: delete_op, revision: 2)

      freeze_room!(room)

      assert {:ok, again} =
               edit_message(message.id, u1, room.id, "v2", operation_id: edit_op, revision: 1)

      assert again.id == edited.id

      assert {:ok, deleted_again} =
               delete_message(message.id, u1, room.id, operation_id: delete_op, revision: 2)

      assert deleted_again.id == deleted.id
    end

    test "an edit past the length bound is a changeset, not a crash", ctx do
      %{room: room, u1: u1} = ctx
      {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "mine"})
      body = String.duplicate("x", 10_001)

      assert {:error, %Ecto.Changeset{errors: [body: {_, meta}]}} =
               edit_message(message.id, u1, room.id, body)

      assert meta[:count] == 10_000
      assert Repo.get!(Message, message.id).revision == 1
    end
  end

  describe "idempotency" do
    test "a resend returns the same message and writes no second event", ctx do
      %{room: room, u1: u1} = ctx
      params = %Send{body: "once", client_message_id: Ecto.UUID.generate()}

      assert {:ok, first} = Chat.send_message(room.id, u1, params)
      events = Repo.aggregate(from(e in RoomEvent, where: e.room_id == ^room.id), :count)

      assert {:ok, again} = Chat.send_message(room.id, u1, params)
      assert again.id == first.id
      assert Repo.aggregate(from(e in RoomEvent, where: e.room_id == ^room.id), :count) == events
    end

    test "defaults written out are the same request, a changed body is a conflict", ctx do
      %{room: room, u1: u1} = ctx
      id = Ecto.UUID.generate()

      assert {:ok, first} =
               Chat.send_message(room.id, u1, %Send{body: "x", client_message_id: id})

      assert {:ok, again} =
               Chat.send_message(room.id, u1, %Send{
                 body: "x",
                 type: "text",
                 custom: %{},
                 silent: false,
                 reply_to_id: nil,
                 client_message_id: id
               })

      assert again.id == first.id

      assert {:error, :operation_conflict} =
               Chat.send_message(room.id, u1, %Send{body: "y", client_message_id: id})

      assert {:error, :operation_conflict} =
               Chat.send_message(room.id, u1, %Send{
                 body: "x",
                 silent: true,
                 client_message_id: id
               })
    end

    test "an operation id is one namespace across send, edit and reaction", ctx do
      %{room: room, u1: u1} = ctx
      id = Ecto.UUID.generate()
      {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "x", client_message_id: id})

      assert {:error, :operation_conflict} =
               edit_message(message.id, u1, room.id, "y", operation_id: id)
    end

    test "two concurrent identical sends make one message", ctx do
      %{room: room, u1: u1} = ctx
      params = %Send{body: "race", client_message_id: Ecto.UUID.generate()}

      results =
        1..2
        |> Enum.map(fn _ -> Task.async(fn -> Chat.send_message(room.id, u1, params) end) end)
        |> Task.await_many(10_000)

      assert [{:ok, a}, {:ok, b}] = results
      assert a.id == b.id
      assert Repo.aggregate(from(m in Message, where: m.room_id == ^room.id), :count) == 1
      assert Repo.aggregate(ClientOperation, :count) == 1
    end

    test "a send that failed validation can be retried with the same id", ctx do
      %{room: room, u1: u1} = ctx
      id = Ecto.UUID.generate()
      long = String.duplicate("x", 10_001)

      assert {:error, %Ecto.Changeset{}} =
               Chat.send_message(room.id, u1, %Send{body: long, client_message_id: id})

      assert {:ok, message} =
               Chat.send_message(room.id, u1, %Send{body: "short", client_message_id: id})

      assert message.body == "short"
    end

    test "a retry after leaving the room is refused (room_not_found on the wire)", ctx do
      %{u1: u1, u2: u2} = ctx
      group = group_room_fixture(u1, [u2])
      params = %Send{body: "x", client_message_id: Ecto.UUID.generate()}
      assert {:ok, _} = Chat.send_message(group.id, u2, params)
      assert {:ok, _} = Chat.remove_member(group.id, u1, u2)
      assert {:error, :not_member} = Chat.send_message(group.id, u2, params)
    end
  end

  describe "size bounds" do
    test "a body of 10,000 code points is accepted and 10,001 is not", ctx do
      %{room: room, u1: u1} = ctx
      emoji = "\u{1F600}"

      assert {:ok, message} =
               Chat.send_message(room.id, u1, %Send{body: String.duplicate(emoji, 10_000)})

      assert String.length(message.body) == 10_000

      assert {:error, %Ecto.Changeset{} = changeset} =
               Chat.send_message(room.id, u1, %Send{body: String.duplicate(emoji, 10_001)})

      assert [%{field: "body", code: "too_long", limit: 10_000}] =
               NaradaWeb.ErrorCodes.changeset_fields(changeset)
    end

    test "custom is bounded by its compact JSON bytes", ctx do
      %{room: room, u1: u1} = ctx
      # {"k":"…"} is 8 bytes of structure around the value.
      fits = %{"k" => String.duplicate("x", Message.custom_max_bytes() - 8)}
      over = %{"k" => String.duplicate("x", Message.custom_max_bytes() - 7)}
      assert byte_size(Jason.encode!(fits)) == 16_384
      assert byte_size(Jason.encode!(over)) == 16_385

      assert {:ok, _} = Chat.send_message(room.id, u1, %Send{custom: fits})

      assert {:error, %Ecto.Changeset{} = changeset} =
               Chat.send_message(room.id, u1, %Send{custom: over})

      assert [%{field: "custom", code: "too_long", limit: 16_384}] =
               NaradaWeb.ErrorCodes.changeset_fields(changeset)
    end
  end
end
