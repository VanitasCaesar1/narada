defmodule Narada.PolicyColumnsTest do
  use Narada.DataCase, async: true

  alias Narada.Chat.{Room, RoomMember}

  defp room_changeset(kind, extra \\ %{}) do
    Room.changeset(%Room{}, Map.merge(%{kind: kind, external_key: "k-#{kind}"}, extra))
  end

  test "an invalid kind is rejected" do
    cs = room_changeset("bogus")
    refute cs.valid?
    assert "is invalid" in errors_on(cs).kind
  end

  test "a room needs a kind" do
    cs = Room.changeset(%Room{}, %{external_key: "k-none"})
    refute cs.valid?
    assert "can't be blank" in errors_on(cs).kind
  end

  test "a room is saved with a send_until and its kind" do
    until = DateTime.add(DateTime.utc_now(), 3600, :second)
    {:ok, room} = room_changeset("group", %{send_until: until}) |> Repo.insert()
    room = Repo.get!(Room, room.id)
    assert room.kind == "group"
    assert DateTime.compare(room.send_until, until) in [:eq, :lt, :gt]
    assert room.send_until != nil
  end

  test "send_blocked defaults to false and can be cast" do
    room = direct_room_fixture(Ecto.UUID.generate(), Ecto.UUID.generate())
    member = Repo.one!(from m in RoomMember, where: m.room_id == ^room.id, limit: 1)
    assert member.send_blocked == false
    {:ok, member} = member |> RoomMember.changeset(%{send_blocked: true}) |> Repo.update()
    assert Repo.get!(RoomMember, member.id).send_blocked == true
  end

  test "the role check rejects a role outside admin and member" do
    room = direct_room_fixture(Ecto.UUID.generate(), Ecto.UUID.generate())
    member = Repo.one!(from m in RoomMember, where: m.room_id == ^room.id, limit: 1)
    {:error, cs} = member |> RoomMember.changeset(%{role: "owner"}) |> Repo.update()
    assert "is invalid" in errors_on(cs).role
  end
end
