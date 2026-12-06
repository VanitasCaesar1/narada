defmodule Narada.MembershipEpochsTest do
  use Narada.DataCase, async: false
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat
  alias Narada.Chat.RoomMember
  alias Narada.Ledger

  test "leaving preserves bounded history and rejoining creates a new active generation" do
    admin_id = Ecto.UUID.generate()
    member_id = Ecto.UUID.generate()

    room = group_room_fixture(admin_id, [member_id])

    {:ok, visible} = Chat.send_message(room.id, admin_id, %Send{body: "before leave"})
    assert {:ok, _member} = Chat.remove_member(room.id, admin_id, member_id)
    refute Chat.member?(room.id, member_id)

    first_epoch =
      Repo.get_by!(RoomMember, room_id: room.id, user_id: member_id, generation: 1)

    assert first_epoch.left_sequence == 2
    assert {:ok, _after_leave} = Chat.send_message(room.id, admin_id, %Send{body: "after leave"})

    assert {:ok, history} = Ledger.history(room.id, member_id, generation: 1)
    assert Enum.map(history.data, & &1.id) == [visible.id]
    assert history.history_end_sequence == 2

    assert {:ok, member} = Chat.ensure_member(room, %{user_id: member_id, role: "member"})
    assert member.generation == 2
    assert is_nil(member.left_sequence)

    assert Repo.aggregate(
             from(epoch in RoomMember,
               where:
                 epoch.room_id == ^room.id and epoch.user_id == ^member_id and
                   is_nil(epoch.left_sequence)
             ),
             :count
           ) == 1
  end
end
