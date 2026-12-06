defmodule Narada.Ledger.EventTypeTest do
  use Narada.DataCase, async: false

  import NaradaWeb.SpecAssertions

  alias Narada.{Attachments, Chat, Ledger}
  alias Narada.Chat.MessageParams.{Reaction, Send}
  alias Narada.Chat.{Room, RoomEvent}
  alias Narada.Ledger.EventType
  alias Narada.Storage.Memory
  alias NaradaWeb.RoomEventJSON

  @payload_schemas %{
    "message.created" => "MessageCreatedPayload",
    "message.edited" => "MessageEditedPayload",
    "message.deleted" => "MessageDeletedPayload",
    "reaction.added" => "ReactionAddedPayload",
    "reaction.removed" => "ReactionRemovedPayload",
    "attachment.attached" => "AttachmentAttachedPayload",
    "attachment.deleted" => "AttachmentDeletedPayload",
    "membership.joined" => "MembershipJoinedPayload",
    "membership.updated" => "MembershipUpdatedPayload",
    "membership.profile_updated" => "MembershipProfileUpdatedPayload",
    "membership.left" => "MembershipLeftPayload",
    "room.updated" => "RoomUpdatedPayload"
  }

  setup do
    admin = Ecto.UUID.generate()
    other = Ecto.UUID.generate()
    room = group_room_fixture(admin, [other], %{name: "G"})
    %{room: room, admin: admin, other: other}
  end

  defp events(room_id, type \\ nil) do
    query = from(e in RoomEvent, where: e.room_id == ^room_id, order_by: e.sequence)
    query = if type, do: where(query, [e], e.type == ^type), else: query
    Repo.all(query)
  end

  defp react(message_id, user_id, room_id, present) do
    {:ok, _} =
      Chat.set_reaction(user_id, room_id, %Reaction{
        message_id: message_id,
        emoji: "👍",
        present: present
      })
  end

  # Produces at least one event of every type through the code that writes them.
  defp write_every_type(%{room: room, admin: admin, other: other}) do
    {:ok, message} = Chat.send_message(room.id, other, %Send{body: "secret", custom: %{"k" => 1}})
    react(message.id, admin, room.id, true)
    react(message.id, admin, room.id, false)
    {:ok, _} = edit_message(message.id, other, room.id, "second")

    newcomer = user_id_fixture()
    {:ok, _} = Chat.ensure_member(room, %{user_id: newcomer, role: "member"})
    {:ok, _} = Chat.ensure_member(room, %{user_id: newcomer, role: "admin"})
    {:ok, _} = Chat.ensure_member(room, %{user_id: newcomer, display_name: "New"})
    {:ok, _} = Chat.remove_member(room.id, admin, newcomer)

    body = :binary.copy("a", 1_024)
    attrs = file_attrs(body: body)
    {:ok, [allocation]} = Attachments.allocate(room.id, other, [attrs])
    :ok = Memory.put(allocation.storage_key, body, allocation.upload.headers["content-md5"])
    {:ok, _} = Attachments.complete(allocation.id, other)
    {:ok, with_file} = Chat.send_message(room.id, other, %Send{body: "file"})

    {:ok, [attachment]} =
      Attachments.attach(with_file.id, other, [allocation.id], Ecto.UUID.generate())

    {:ok, _} = Attachments.delete_attachment(attachment.id, other)
    {:ok, _} = Attachments.confirm_deletion(attachment.id)

    {:ok, _} = delete_message(message.id, other, room.id)
    :ok
  end

  test "all/0 lists the 12 types and the changeset refuses any other", %{room: room} do
    assert length(EventType.all()) == 12
    assert Enum.sort(EventType.all()) == Enum.sort(Map.keys(@payload_schemas))

    changeset =
      RoomEvent.changeset(%RoomEvent{}, %{
        room_id: room.id,
        sequence: 99,
        type: "message.new",
        payload: %{}
      })

    refute changeset.valid?
    assert %{type: ["is invalid"]} = errors_on(changeset)

    assert {:error, _} =
             Ledger.insert_event(Repo, %{room_id: room.id, sequence: 99, type: "x", payload: %{}})
  end

  test "every stored payload of each type validates, before and after redaction", ctx do
    {:ok, redactable} = Chat.send_message(ctx.room.id, ctx.other, %Send{body: "early"})
    {:ok, _} = edit_message(redactable.id, ctx.other, ctx.room.id, "later")

    write_every_type(ctx)

    stored = events(ctx.room.id)

    assert stored |> Enum.map(& &1.type) |> Enum.uniq() |> Enum.sort() ==
             Enum.sort(EventType.all()) -- ["room.updated"]

    for event <- stored do
      schema = Map.fetch!(@payload_schemas, event.type)
      # `attachments` is added when an event is read, never stored.
      refute Map.has_key?(event.payload, "attachments")
      assert_schema(RoomEventJSON.event(event).payload, schema)
      assert_schema(RoomEventJSON.event(event), "RoomEvent")
      assert_wire_timestamps(event.payload)
    end

    redacted =
      for e <- stored,
          e.type in ["message.created", "message.edited"],
          e.payload["redacted"],
          do: e

    assert redacted != []

    for event <- redacted do
      assert event.payload["body"] == nil
      assert event.payload["custom"] == %{}
      assert RoomEventJSON.event(event).payload["redacted"] == true
    end

    # `room.updated` has no writer in Chat outside the admin upsert, so build it directly.
    room = Repo.get!(Room, ctx.room.id)
    assert_schema(EventType.room_updated(room, ["name"]), "RoomUpdatedPayload")
  end

  test "render/2 defaults redacted to false for a row written before the field existed" do
    assert %{"redacted" => false} = EventType.render("message.created", %{"id" => "x"})
    assert %{"redacted" => true} = EventType.render("message.edited", %{"redacted" => true})
    assert EventType.render("reaction.added", %{"emoji" => "x"}) == %{"emoji" => "x"}
  end

  test "render/3 sets attachments from the map and leaves other types alone" do
    attachment = %Narada.Attachments.Attachment{
      id: "a1",
      content_type: "image/png",
      size_bytes: 3,
      filename: "a.png",
      metadata: %{"w" => 1}
    }

    by_message = %{"m1" => [attachment]}

    rendered = [
      %{
        "id" => "a1",
        "content_type" => "image/png",
        "size_bytes" => 3,
        "filename" => "a.png",
        "metadata" => %{"w" => 1}
      }
    ]

    for type <- ["message.created", "message.edited"] do
      assert EventType.render(type, %{"id" => "m1"}, by_message)["attachments"] == rendered
      assert EventType.render(type, %{"id" => "m2"}, by_message)["attachments"] == []

      assert EventType.render(type, %{"id" => "m1", "redacted" => true}, by_message)[
               "attachments"
             ] == []

      assert EventType.render(type, %{"id" => "m1"})["attachments"] == []
    end

    assert EventType.render("message.deleted", %{"id" => "m1"}, by_message) == %{"id" => "m1"}
  end

  test "an edit carries no reactions or receipts and a reaction carries no op", ctx do
    {:ok, message} = Chat.send_message(ctx.room.id, ctx.other, %Send{body: "one"})
    react(message.id, ctx.admin, ctx.room.id, true)
    {:ok, _} = edit_message(message.id, ctx.other, ctx.room.id, "two")

    [edit] = events(ctx.room.id, "message.edited")
    refute Map.has_key?(edit.payload, "reactions")
    refute Map.has_key?(edit.payload, "receipts")

    [reaction] = events(ctx.room.id, "reaction.added")
    refute Map.has_key?(reaction.payload, "op")

    assert reaction.payload == %{
             "message_id" => message.id,
             "user_id" => ctx.admin,
             "emoji" => "👍"
           }
  end

  test "send_blocked alone writes no event and a role change writes one with its room_id", ctx do
    {:ok, _} = Chat.ensure_member(ctx.room, %{user_id: ctx.other, role: "member"})
    before = length(events(ctx.room.id))

    {:ok, member} = Chat.ensure_member(ctx.room, %{user_id: ctx.other, send_blocked: true})
    assert member.send_blocked
    assert length(events(ctx.room.id)) == before

    {:ok, _} = Chat.ensure_member(ctx.room, %{user_id: ctx.other, role: "admin"})
    assert [event] = events(ctx.room.id, "membership.updated")
    assert event.payload["changed"] == ["role"]
    assert event.payload["room_id"] == ctx.room.id
    assert event.payload["user_id"] == ctx.other
  end

  test "membership.left records cause, reason and actor for each way out", ctx do
    %{room: room, admin: admin, other: other} = ctx
    leaver = user_id_fixture()
    removed = user_id_fixture()
    for id <- [leaver, removed], do: {:ok, _} = Chat.ensure_member(room, %{user_id: id})
    system = Narada.Accounts.system_user_id()

    {:ok, _} = Chat.remove_member(room.id, leaver, leaver)
    {:ok, _} = Chat.remove_member(room.id, admin, removed)
    assert {:ok, :removed} = Chat.remove_member_by_admin(room.id, other, "bye")
    {:ok, third} = Chat.ensure_member(room, %{user_id: user_id_fixture()})
    assert {:ok, :removed} = Chat.remove_member_by_admin(room.id, third.user_id, nil)

    left =
      for e <- events(room.id, "membership.left") do
        {e.payload["user_id"], e.payload["cause"], e.payload["reason"], e.actor_id}
      end

    assert [
             {^leaver, "left", nil, ^leaver},
             {^removed, "removed", nil, ^admin},
             {^other, "removed_by_host", "bye", ^system},
             {third_id, "removed_by_host", nil, ^system}
           ] = left

    assert third_id == third.user_id
    assert Enum.empty?(events(room.id, "membership.revoked"))
  end
end
