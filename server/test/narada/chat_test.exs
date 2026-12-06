defmodule Narada.ChatTest do
  use Narada.DataCase, async: false
  alias Narada.Chat.MessageParams.{Reaction, Send}
  alias Narada.Chat
  alias Narada.Ledger
  alias NaradaWeb.RoomJSON

  setup do
    u1 = Ecto.UUID.generate()
    u2 = Ecto.UUID.generate()

    room =
      room_fixture(%{kind: "direct"}, [
        %{user_id: u1, role: "member", display_name: "A"},
        %{user_id: u2, role: "member", display_name: "B"}
      ])

    %{room: room, u1: u1, u2: u2}
  end

  test "a 9,000-character random body sends", %{room: room, u1: u1} do
    body = Base.encode64(:crypto.strong_rand_bytes(6_750))
    assert String.length(body) == 9_000
    assert {:ok, message} = Chat.send_message(room.id, u1, %Send{body: body})
    assert message.body == body
  end

  test "120 ZWJ family emoji send and the inbox preview keeps them whole", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    family = "\u{1F468}\u200D\u{1F469}\u200D\u{1F467}\u200D\u{1F466}"
    body = String.duplicate(family, 120)
    assert {:ok, _message} = Chat.send_message(room.id, u1, %Send{body: body})
    row = Enum.find(Chat.list_inbox(u2), &(&1.room.id == room.id))
    assert RoomJSON.room(row).last_message_preview == body
  end

  test "a message without a sender is rejected by the database", %{room: room, u1: u1} do
    {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "x"})

    assert_raise Postgrex.Error, ~r/not_null_violation|null value/, fn ->
      Repo.update_all(
        from(m in Narada.Chat.Message, where: m.id == ^message.id),
        set: [sender_id: nil]
      )
    end
  end

  test "adding a member whose user row does not exist is user_not_found", %{u1: u1, u2: u2} do
    room = group_room_fixture(u1, [u2])

    assert {:error, :user_not_found} =
             Chat.ensure_member(room, %{user_id: Ecto.UUID.generate(), role: "member"})
  end

  test "a member carries the subject of its user", %{u1: u1, u2: u2} do
    room = group_room_fixture(u1, [u2])
    assert %{subject: subject} = Chat.get_member(room.id, u1)
    assert subject == subject_for(u1)

    joiner = user_id_fixture()
    {:ok, member} = Chat.ensure_member(room, %{user_id: joiner})
    assert member.subject == subject_for(joiner)
  end

  test "rejects 101st group member", %{u1: u1, u2: u2} do
    members =
      [%{user_id: u1, role: "admin"}, %{user_id: u2, role: "member"}] ++
        Enum.map(1..98, fn _ -> %{user_id: Ecto.UUID.generate(), role: "member"} end)

    room = room_fixture(%{kind: "group"}, members)

    assert {:error, {:member_limit, 100}} =
             Chat.ensure_member(room, %{user_id: user_id_fixture(), role: "member"})
  end

  test "non-member cannot list", %{room: room} do
    assert {:error, :not_member} = Ledger.history(room.id, Ecto.UUID.generate())
  end

  test "send persists and a frozen room rejects", %{room: room, u1: u1} do
    assert {:ok, msg} = Chat.send_message(room.id, u1, %Send{body: "hello"})
    assert msg.body == "hello"

    frozen = freeze_room!(room)
    assert {:error, :room_frozen} = Chat.send_message(frozen.id, u1, %Send{body: "nope"})
  end

  test "send is refused for a blocked member and after send_until", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    room.id |> Chat.get_member(u1) |> blocked!()
    assert {:error, :send_blocked} = Chat.send_message(room.id, u1, %Send{body: "blocked"})
    assert {:ok, _} = Chat.send_message(room.id, u2, %Send{body: "peer is not blocked"})

    past = DateTime.add(DateTime.utc_now(), -60, :second)
    room |> Ecto.Changeset.change(send_until: past) |> Repo.update!()
    assert {:error, :send_window_closed} = Chat.send_message(room.id, u2, %Send{body: "too late"})

    future = DateTime.add(DateTime.utc_now(), 3600, :second)
    room |> Ecto.Changeset.change(send_until: future) |> Repo.update!()
    assert {:ok, _} = Chat.send_message(room.id, u2, %Send{body: "still open"})
  end

  test "edit own only; hide; react; search; silent no unread", %{u1: u1, u2: u2} do
    room =
      direct_room_fixture(%{user_id: u1, role: "member", display_name: "A"}, %{
        user_id: u2,
        role: "member",
        display_name: "B"
      })

    assert {:ok, msg} = Chat.send_message(room.id, u1, %Send{body: "findme-unique"})
    assert {:ok, edited} = edit_message(msg.id, u1, room.id, "findme-edited")
    assert edited.body == "findme-edited"
    assert {:error, :forbidden} = edit_message(msg.id, u2, room.id, "hack")

    assert {:ok, dm_msg} = Chat.send_message(room.id, u1, %Send{body: "hide-me"})
    assert {:ok, _} = Chat.hide_message(dm_msg.id, u2, room.id)
    assert {:ok, page} = Ledger.history(room.id, u2)
    refute Enum.any?(page.data, &(&1.id == dm_msg.id))

    assert {:ok, _} = react(msg.id, u2, room.id)
    assert {:ok, %{data: hits}} = Chat.search_messages_v1(room.id, u1, query: "findme")
    assert Enum.any?(hits, &(&1.id == msg.id))

    m2 = Chat.get_member(room.id, u2)
    before = m2.unread_count

    assert {:ok, _, :created} =
             Chat.send_server_message(room, Narada.Accounts.system_user_id(), %Send{
               body: "sys",
               silent: true,
               type: "system"
             })

    m2b = Chat.get_member(room.id, u2)
    assert m2b.unread_count == before
  end

  test "leave and removal write membership.left with their cause", %{u1: u1, u2: u2} do
    group =
      group_room_fixture(
        %{user_id: u1, role: "admin", display_name: "A"},
        [%{user_id: u2, role: "member", display_name: "B"}],
        %{name: "G"}
      )

    third = user_id_fixture()
    assert {:ok, _} = Chat.ensure_member(group, %{user_id: third, role: "member"})
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.topic(group.id))

    assert {:ok, _} = Chat.remove_member(group.id, u2, u2)
    assert {:ok, _} = Chat.remove_member(group.id, u1, third)

    assert_receive {"room.event",
                    %{type: "membership.left", actor_id: ^u2, payload: %{"user_id" => ^u2} = left}}

    assert left["cause"] == "left"
    assert left["reason"] == nil

    assert_receive {"room.event",
                    %{
                      type: "membership.left",
                      actor_id: ^u1,
                      payload: %{"user_id" => ^third} = removed
                    }}

    assert removed["cause"] == "removed"
    assert removed["reason"] == nil
    refute_receive {"member.removed", _}, 50

    sync =
      Narada.Repo.all(
        from s in Narada.Sync.UserSyncEvent,
          where: s.user_id == ^third and s.type == "membership.left"
      )

    assert [%{payload: %{"removed" => true, "generation" => 1, "cause" => "removed"}}] = sync
  end

  test "remove_member broadcasts and enforces admin", %{u1: u1, u2: u2} do
    group =
      group_room_fixture(
        %{user_id: u1, role: "admin", display_name: "A"},
        [%{user_id: u2, role: "member", display_name: "B"}],
        %{name: "G"}
      )

    outsider = user_id_fixture()
    assert {:ok, _} = Chat.ensure_member(group, %{user_id: outsider, role: "member"})
    assert {:ok, _} = Chat.remove_member(group.id, u1, outsider)
    refute Chat.member?(group.id, outsider)
    assert {:error, :not_permitted} = Chat.remove_member(group.id, u2, u1)
    assert {:error, :not_member} = Chat.remove_member(group.id, Ecto.UUID.generate(), u1)
  end

  test "admin removal takes any member with a free-form reason and is idempotent", %{
    u1: admin_id,
    u2: other_id
  } do
    room = group_room_fixture(admin_id, [other_id])
    member_id = user_id_fixture()
    assert {:ok, _} = Chat.ensure_member(room, %{user_id: member_id, role: "member"})
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.topic(room.id))

    assert {:ok, :removed} = Chat.remove_member_by_admin(room.id, member_id, "left the team")
    refute Chat.member?(room.id, member_id)

    assert_receive {"room.event",
                    %{
                      room_id: room_id,
                      type: "membership.left",
                      payload: %{
                        "user_id" => ^member_id,
                        "cause" => "removed_by_host",
                        "reason" => "left the team"
                      }
                    }}

    assert room_id == room.id

    assert {:ok, :already_absent} = Chat.remove_member_by_admin(room.id, member_id, "again")
    refute_receive {"room.event", %{type: "membership.left"}}, 100

    assert {:error, :last_admin} = Chat.remove_member_by_admin(room.id, admin_id, "no admin left")
    assert {:ok, _} = Chat.ensure_member(room, %{user_id: other_id, role: "admin"})
    assert {:ok, :removed} = Chat.remove_member_by_admin(room.id, admin_id, "admin removed")
    refute Chat.member?(room.id, admin_id)
    assert Chat.member?(room.id, other_id)

    for reason <- ["", String.duplicate("x", 65), 12] do
      assert {:error, %Ecto.Changeset{}} = Chat.normalize_removal_reason(reason)
    end

    assert {:ok, nil} = Chat.normalize_removal_reason(nil)
    assert {:ok, _} = Chat.normalize_removal_reason(String.duplicate("x", 64))
  end

  test "non-group membership cannot be mutated", %{room: room, u1: u1, u2: u2} do
    assert {:error, :direct_members_fixed} =
             Chat.ensure_member(room, %{user_id: user_id_fixture(), role: "member"})

    assert {:error, :not_group} = Chat.remove_member(room.id, u1, u2)
  end

  test "DM creation and upsert require the same two members", %{u1: u1, u2: u2} do
    key = "dm-exact-#{Ecto.UUID.generate()}"

    assert {:error, :invalid_dm_members} =
             Chat.create_room(%{kind: "direct", external_key: key}, [
               %{user_id: u1, subject: subject_for(u1)}
             ])

    assert {:ok, room} =
             Chat.create_room(%{kind: "direct", external_key: key}, [
               %{user_id: u1, subject: subject_for(u1)},
               %{user_id: u2, subject: subject_for(u2)}
             ])

    assert {:error, :direct_members_fixed} =
             Chat.upsert_room_by_key(key, %{
               "kind" => "direct",
               "members" => [
                 %{"subject" => subject_for(u1)},
                 %{"subject" => Ecto.UUID.generate()}
               ]
             })

    assert Enum.sort(Enum.map(room.members, & &1.user_id)) == Enum.sort([u1, u2])
  end

  test "public send rejects server-managed message fields", %{room: room, u1: u1} do
    assert {:error, :reserved_type} =
             Chat.send_message(room.id, u1, %Send{body: "system", type: "system", silent: true})
  end

  test "message_multi rolls back with its enclosing transaction", %{room: room, u1: u1} do
    body = "rollback-#{Ecto.UUID.generate()}"
    job_count = Repo.aggregate(Oban.Job, :count)

    result =
      Ecto.Multi.new()
      |> Chat.message_multi(:message, room, u1, %Send{body: body})
      |> Ecto.Multi.run(:force_rollback, fn _repo, _changes -> {:error, :forced} end)
      |> Narada.Repo.transaction()

    assert {:error, :force_rollback, :forced, _changes} = result
    refute Narada.Repo.get_by(Narada.Chat.Message, body: body)
    assert Repo.aggregate(Oban.Job, :count) == job_count
  end

  test "a send authorized from a stale room struct is refused under the room lock", %{
    room: room,
    u1: u1
  } do
    assert room.frozen == false
    freeze_room!(room)

    result =
      Ecto.Multi.new()
      |> Chat.message_multi(:message, room, u1, %Send{body: "stale"})
      |> Repo.transaction()

    assert {:error, {:message, :ledger}, :room_frozen, _changes} = result
    refute Repo.get_by(Narada.Chat.Message, body: "stale")
  end

  test "a retry with the same client_message_id after a freeze returns the original", %{
    room: room,
    u1: u1
  } do
    attrs = %Send{body: "once", client_message_id: Ecto.UUID.generate()}
    assert {:ok, first} = Chat.send_message(room.id, u1, attrs)

    freeze_room!(room)
    assert {:ok, again} = Chat.send_message(room.id, u1, attrs)
    assert again.id == first.id
    assert {:error, :room_frozen} = Chat.send_message(room.id, u1, %Send{body: "new"})
  end

  test "a member can hide a message in a frozen room", %{room: room, u1: u1, u2: u2} do
    {:ok, msg} = Chat.send_message(room.id, u1, %Send{body: "to hide"})
    freeze_room!(room)
    assert {:ok, _} = Chat.hide_message(msg.id, u2, room.id)
  end

  test "a send-blocked member can hide a message", %{room: room, u1: u1, u2: u2} do
    {:ok, msg} = Chat.send_message(room.id, u2, %Send{body: "to hide"})
    room.id |> Chat.get_member(u1) |> blocked!()
    assert {:error, :send_blocked} = Chat.send_message(room.id, u1, %Send{body: "blocked"})
    assert {:ok, _} = Chat.hide_message(msg.id, u1, room.id)
  end

  test "a non-member cannot hide a message in a frozen room", %{room: room, u1: u1} do
    {:ok, msg} = Chat.send_message(room.id, u1, %Send{body: "to hide"})
    outsider = user_id_fixture()
    freeze_room!(room)
    assert {:error, :not_member} = Chat.hide_message(msg.id, outsider, room.id)
  end

  test "a non-silent system message from the system user raises unread_count", %{
    room: room,
    u1: u1
  } do
    before = Chat.get_member(room.id, u1).unread_count
    sender = Narada.Accounts.system_user_id()

    assert {:ok, message, :created} =
             Chat.send_server_message(room, sender, %Send{
               body: "welcome",
               silent: false,
               type: "system"
             })

    assert message.sender_id == sender
    assert Chat.get_member(room.id, u1).unread_count == before + 1
  end

  test "list_inbox preloads all members with peer display_name", %{u1: u1, u2: u2} do
    dm =
      direct_room_fixture(
        %{user_id: u1, role: "member", display_name: "A", avatar_url: "https://a.test/a.png"},
        %{user_id: u2, role: "member", display_name: "B", avatar_url: "https://b.test/b.png"}
      )

    [row] = Enum.filter(Chat.list_inbox(u1), &(&1.room.id == dm.id))
    member_ids = Enum.map(row.room.members, & &1.user_id) |> Enum.sort()
    assert member_ids == Enum.sort([u1, u2])

    peer = Enum.find(row.room.members, &(&1.user_id == u2))
    assert peer.display_name == "B"
    assert peer.avatar_url == "https://b.test/b.png"
  end

  test "inbox payload identifies the latest message sender", %{room: room, u1: u1, u2: u2} do
    assert {:ok, _message} = Chat.send_message(room.id, u2, %Send{body: "from the peer"})

    row = Enum.find(Chat.list_inbox(u1), &(&1.room.id == room.id))

    assert %{last_message_preview: "from the peer", last_message_sender_id: ^u2} =
             RoomJSON.room(row)
  end

  test "inbox rows batch the visible preview and unread count, matching per-room lookups",
       %{room: direct, u1: u1, u2: u2} do
    u3 = user_id_fixture()

    group = group_room_fixture(u1, [u2])

    {:ok, _} = Chat.send_message(group.id, u1, %Send{body: "before u3 joined"})
    {:ok, hidden} = Chat.send_message(group.id, u2, %Send{body: "u1 hides this"})
    {:ok, _} = Chat.ensure_member(group, %{user_id: u3, role: "member"})
    {:ok, _} = Chat.send_message(group.id, u2, %Send{body: "after u3 joined"})
    {:ok, _} = Chat.send_message(direct.id, u2, %Send{body: "direct message"})
    {:ok, _} = Chat.hide_message(hidden.id, u1, group.id)

    for user <- [u1, u2, u3] do
      batched = Chat.list_inbox(user)

      for row <- batched do
        assert RoomJSON.room(row) == RoomJSON.room(Chat.room_row(row.room, row.membership))
      end
    end

    [u3_group] = Chat.list_inbox(u3)
    u3_json = RoomJSON.room(u3_group)
    assert u3_json.last_message_preview == "after u3 joined"
    assert u3_json.unread_count == 1

    assert [%{room: %{id: first}} | _] = Chat.list_inbox(u2)
    assert first == direct.id
  end

  test "upsert refreshes blank member avatar_url", %{u1: u1, u2: u2} do
    key = "dm-#{u1}-#{u2}-avatar-refresh"

    _ =
      direct_room_fixture(
        %{user_id: u1, role: "member", display_name: "A"},
        %{user_id: u2, role: "member", display_name: "B"},
        %{external_key: key}
      )

    {:ok, room, :updated} =
      Chat.upsert_room_by_key(key, %{
        "kind" => "direct",
        "members" => [
          %{
            "subject" => subject_for(u1),
            "display_name" => "A",
            "avatar_url" => "https://a.test/a.png"
          },
          %{
            "subject" => subject_for(u2),
            "display_name" => "Bee",
            "avatar_url" => "https://b.test/b.png"
          }
        ]
      })

    peer = Enum.find(room.members, &(&1.user_id == u2))
    assert peer.display_name == "Bee"
    assert peer.avatar_url == "https://b.test/b.png"
  end

  test "get_room takes only a lowercase UUID, never an external_key", %{u1: u1, u2: u2} do
    key = "dm-#{u1}-#{u2}"

    dm =
      direct_room_fixture(
        %{user_id: u1, role: "member", display_name: "A"},
        %{user_id: u2, role: "member", display_name: "B"},
        %{external_key: key}
      )

    assert Chat.get_room(dm.id).id == dm.id
    assert Chat.get_room(key) == nil
    assert Chat.get_room(String.upcase(dm.id)) == nil
    assert Chat.get_room(nil) == nil
    assert Chat.get_room(123) == nil
    assert Chat.get_room(Ecto.UUID.generate()) == nil
  end

  test "update_member_preferences changes nothing when one action is not permitted", %{
    room: room,
    u1: u1
  } do
    put_policy_overrides(%{"direct" => %{"member" => %{"archive" => false}}})

    assert {:error, :not_permitted} =
             Chat.update_member_preferences(room.id, u1, %{
               notifications_muted: true,
               archived: true
             })

    member = Chat.get_member(room.id, u1)
    refute member.notifications_muted
    assert is_nil(member.archived_at)

    assert {:ok, %{notifications_muted: true}} =
             Chat.update_member_preferences(room.id, u1, %{notifications_muted: true})

    assert {:error, :room_not_found} =
             Chat.update_member_preferences("not-a-uuid", u1, %{archived: true})

    assert {:error, :not_member} =
             Chat.update_member_preferences(room.id, Ecto.UUID.generate(), %{archived: true})
  end

  test "hide_room is per-member; blocked when the profile lacks it; peer message unhides", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    put_policy_overrides(%{"direct" => %{"member" => %{"hide_room" => false}}})
    assert {:error, :not_permitted} = Chat.hide_room(room.id, u1)
    assert {:error, :not_member} = Chat.hide_room(room.id, Ecto.UUID.generate())
    put_policy_overrides(%{})

    dm =
      direct_room_fixture(%{user_id: u1, role: "member", display_name: "A"}, %{
        user_id: u2,
        role: "member",
        display_name: "B"
      })

    assert {:ok, _} = Chat.hide_room(dm.id, u1)
    refute Enum.any?(Chat.list_inbox(u1), &(&1.room.id == dm.id))
    assert Enum.any?(Chat.list_inbox(u2), &(&1.room.id == dm.id))

    assert {:ok, _} = Chat.send_message(dm.id, u2, %Send{body: "hey again"})
    assert Enum.any?(Chat.list_inbox(u1), &(&1.room.id == dm.id))
  end

  test "archive is per-member and works in a frozen room; stays archived on peer message", %{
    room: frozen_room,
    u1: u1,
    u2: u2
  } do
    frozen_room = freeze_room!(frozen_room)
    assert {:ok, _} = Chat.set_archived(frozen_room.id, u1, true)
    refute Enum.any?(Chat.list_inbox(u1), &(&1.room.id == frozen_room.id))
    assert Enum.any?(Chat.list_inbox(u1, archived: true), &(&1.room.id == frozen_room.id))
    assert Enum.any?(Chat.list_inbox(u2), &(&1.room.id == frozen_room.id))
    assert {:ok, _} = Chat.set_archived(frozen_room.id, u1, false)
    assert Enum.any?(Chat.list_inbox(u1), &(&1.room.id == frozen_room.id))

    put_policy_overrides(%{"direct" => %{"member" => %{"archive" => false}}})
    assert {:error, :not_permitted} = Chat.set_archived(frozen_room.id, u1, true)
    put_policy_overrides(%{})

    dm =
      direct_room_fixture(%{user_id: u1, role: "member", display_name: "A"}, %{
        user_id: u2,
        role: "member",
        display_name: "B"
      })

    assert {:ok, _} = Chat.set_archived(dm.id, u1, true)
    refute Enum.any?(Chat.list_inbox(u1), &(&1.room.id == dm.id))
    assert Enum.any?(Chat.list_inbox(u1, archived: true), &(&1.room.id == dm.id))

    assert {:ok, _} = Chat.send_message(dm.id, u2, %Send{body: "still archived"})
    refute Enum.any?(Chat.list_inbox(u1), &(&1.room.id == dm.id))
    assert Enum.any?(Chat.list_inbox(u1, archived: true), &(&1.room.id == dm.id))

    assert {:ok, _} = Chat.set_archived(dm.id, u1, false)
    assert Enum.any?(Chat.list_inbox(u1), &(&1.room.id == dm.id))
    refute Enum.any?(Chat.list_inbox(u1, archived: true), &(&1.room.id == dm.id))
  end

  test "a profile without the permission refuses edit, delete, hide, react and mute", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    assert {:ok, msg} = Chat.send_message(room.id, u1, %Send{body: "restricted msg"})

    put_policy_overrides(%{
      "direct" => %{
        "member" => %{
          "edit_own" => false,
          "delete_own" => false,
          "hide_message" => false,
          "mute" => false,
          "react" => false
        }
      }
    })

    assert {:error, :not_permitted} = Chat.set_notifications_muted(room.id, u1, true)
    assert {:error, :not_permitted} = edit_message(msg.id, u1, room.id, "changed")
    assert {:error, :not_permitted} = delete_message(msg.id, u1, room.id)
    assert {:error, :not_permitted} = Chat.hide_message(msg.id, u2, room.id)
    assert {:error, :not_permitted} = react(msg.id, u2, room.id)

    put_policy_overrides(%{})
    assert {:ok, _} = Chat.set_notifications_muted(room.id, u1, true)
    assert {:ok, _} = edit_message(msg.id, u1, room.id, "changed")
  end

  test "delete_message for everyone within 1h clears body+custom; too_old after", %{
    u1: u1,
    u2: u2
  } do
    room =
      direct_room_fixture(%{user_id: u1, role: "member", display_name: "A"}, %{
        user_id: u2,
        role: "member",
        display_name: "B"
      })

    assert {:ok, msg} =
             Chat.send_message(room.id, u1, %Send{
               body: "with media",
               type: "image",
               custom: %{"url" => "https://example.com/a.jpg"}
             })

    assert {:error, :forbidden} = delete_message(msg.id, u2, room.id)
    assert {:ok, deleted} = delete_message(msg.id, u1, room.id)
    assert deleted.deleted_at
    assert is_nil(deleted.body)
    assert deleted.custom == %{}

    assert {:ok, for_u1} = Ledger.history(room.id, u1)
    assert {:ok, for_u2} = Ledger.history(room.id, u2)

    for page <- [for_u1, for_u2] do
      assert %{deleted_at: deleted_at, body: nil} = Enum.find(page.data, &(&1.id == msg.id))
      assert deleted_at
    end

    assert {:ok, old} = Chat.send_message(room.id, u1, %Send{body: "old"})

    Narada.Repo.update_all(
      from(m in Narada.Chat.Message, where: m.id == ^old.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -3601, :second)]
    )

    assert {:error, :delete_window_closed} = delete_message(old.id, u1, room.id)
    assert {:ok, _} = Chat.hide_message(old.id, u1, room.id)
    assert {:ok, listed} = Ledger.history(room.id, u1)
    refute Enum.any?(listed.data, &(&1.id == old.id))
    assert {:ok, peer_list} = Ledger.history(room.id, u2)
    assert Enum.any?(peer_list.data, &(&1.id == old.id))
  end

  test "edits expire after 15 minutes", %{u1: u1, u2: u2} do
    room = direct_room_fixture(u1, u2)

    {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "original"})

    Repo.update_all(
      from(m in Narada.Chat.Message, where: m.id == ^message.id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -901, :second)]
    )

    assert {:error, :edit_window_closed} = edit_message(message.id, u1, room.id, "late edit")
    assert Repo.get!(Narada.Chat.Message, message.id).body == "original"
  end

  test "mutations require current membership and an open room", %{u1: u1, u2: u2} do
    group = group_room_fixture(u1, [u2])

    {:ok, member_message} = Chat.send_message(group.id, u2, %Send{body: "member message"})
    assert {:ok, _} = Chat.remove_member(group.id, u1, u2)

    assert {:error, :not_member} =
             edit_message(member_message.id, u2, group.id, "former member")

    assert {:error, :not_member} = delete_message(member_message.id, u2, group.id)
    assert {:error, :not_member} = Chat.hide_message(member_message.id, u2, group.id)
    assert {:error, :not_member} = react(member_message.id, u2, group.id)

    dm = direct_room_fixture(u1, u2)

    {:ok, frozen_message} = Chat.send_message(dm.id, u1, %Send{body: "before freeze"})
    freeze_room!(dm)

    assert {:error, :room_frozen} = edit_message(frozen_message.id, u1, dm.id, "blocked")
    assert {:error, :room_frozen} = delete_message(frozen_message.id, u1, dm.id)
    assert {:ok, _} = Chat.hide_message(frozen_message.id, u1, dm.id)
    assert {:error, :room_frozen} = react(frozen_message.id, u1, dm.id)
  end

  test "deleted messages reject further mutation and remain tombstones", %{u1: u1, u2: u2} do
    room = direct_room_fixture(u1, u2)

    {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "remove me"})
    assert {:ok, tombstone} = delete_message(message.id, u1, room.id)
    assert tombstone.deleted_at
    assert is_nil(tombstone.body)

    assert {:error, :message_deleted} = edit_message(message.id, u1, room.id, "restore")
    assert {:error, :message_deleted} = delete_message(message.id, u1, room.id)
    assert {:error, :message_deleted} = Chat.hide_message(message.id, u2, room.id)
    assert {:error, :message_deleted} = react(message.id, u2, room.id)
    assert Repo.get!(Narada.Chat.Message, message.id)
  end

  test "reply targets are same-room and live in application and database", %{u1: u1, u2: u2} do
    first_room = direct_room_fixture(u1, u2)

    second_room = direct_room_fixture(u1, u2)

    {:ok, foreign} = Chat.send_message(second_room.id, u2, %Send{body: "foreign"})

    assert {:error, :invalid_reply} =
             Chat.send_message(first_room.id, u1, %Send{
               body: "bad reply",
               reply_to_id: foreign.id
             })

    invalid =
      Narada.Chat.Message.changeset(%Narada.Chat.Message{}, %{
        room_id: first_room.id,
        sender_id: u1,
        body: "database bypass",
        reply_to_id: foreign.id
      })

    assert {:error, changeset} = Repo.insert(invalid)
    assert "does not exist" in errors_on(changeset).reply_to_id

    assert {:ok, _} = delete_message(foreign.id, u2, second_room.id)

    assert {:error, :invalid_reply} =
             Chat.send_message(second_room.id, u1, %Send{
               body: "deleted reply",
               reply_to_id: foreign.id
             })
  end

  test "search shares history visibility for hides and deletes", %{u1: u1, u2: u2} do
    room = direct_room_fixture(u1, u2)

    {:ok, hidden} = Chat.send_message(room.id, u1, %Send{body: "needle hidden"})
    {:ok, deleted} = Chat.send_message(room.id, u1, %Send{body: "needle deleted"})
    assert {:ok, _} = Chat.hide_message(hidden.id, u2, room.id)
    assert {:ok, _} = delete_message(deleted.id, u1, room.id)

    {:ok, visible} = Chat.send_message(room.id, u1, %Send{body: "needle visible 100%_safe"})

    assert {:ok, %{data: hits}} = Chat.search_messages_v1(room.id, u2, query: "needle")
    assert Enum.map(hits, & &1.id) == [visible.id]

    assert {:ok, %{data: literal_hits}} =
             Chat.search_messages_v1(room.id, u2, query: "100%_safe")

    assert Enum.map(literal_hits, & &1.id) == [visible.id]

    assert {:error, :not_member} =
             Chat.search_messages_v1(room.id, Ecto.UUID.generate(), query: "needle")
  end

  test "client_message_id deduplicates without incrementing unread twice", %{
    room: room,
    u1: u1,
    u2: u2
  } do
    client_message_id = Ecto.UUID.generate()

    assert {:ok, first} =
             Chat.send_message(room.id, u1, %Send{
               body: "retry-safe",
               client_message_id: client_message_id
             })

    unread = Chat.get_member(room.id, u2).unread_count

    assert {:ok, duplicate} =
             Chat.send_message(room.id, u1, %Send{
               body: "retry-safe",
               client_message_id: client_message_id
             })

    assert duplicate.id == first.id
    assert duplicate.client_message_id == client_message_id
    assert Chat.get_member(room.id, u2).unread_count == unread

    assert {:ok, peer_message} =
             Chat.send_message(room.id, u2, %Send{
               body: "same client id, different sender",
               client_message_id: client_message_id
             })

    refute peer_message.id == first.id
    assert Repo.aggregate(Narada.Chat.Message, :count, :id) == 2
  end

  test "repeated delivered and read keep the first timestamps", %{room: room, u1: u1, u2: u2} do
    {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "hi"})

    {:ok, delivered1} = Chat.mark_delivered(message.id, u2)
    {:ok, read1} = Chat.mark_read(message.id, u2)
    Process.sleep(5)
    {:ok, delivered2} = Chat.mark_delivered(message.id, u2)
    {:ok, read2} = Chat.mark_read(message.id, u2)

    assert delivered1.delivered_at
    assert read1.read_at
    assert delivered2.delivered_at == delivered1.delivered_at
    assert read2.read_at == read1.read_at
    assert read2.delivered_at == delivered1.delivered_at
  end

  defp react(message_id, user_id, room_id, present \\ true) do
    Chat.set_reaction(user_id, room_id, %Reaction{
      message_id: message_id,
      emoji: "👍",
      present: present
    })
  end

  defp blocked!(member) do
    member |> Narada.Chat.RoomMember.changeset(%{send_blocked: true}) |> Repo.update!()
  end

  defp put_policy_overrides(overrides) do
    previous = Application.get_env(:narada, Narada.Policy)
    Application.put_env(:narada, Narada.Policy, overrides: overrides)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:narada, Narada.Policy, previous),
        else: Application.delete_env(:narada, Narada.Policy)
    end)
  end
end
