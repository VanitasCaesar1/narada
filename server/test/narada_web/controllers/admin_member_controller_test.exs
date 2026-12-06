defmodule NaradaWeb.Admin.MemberControllerTest do
  use NaradaWeb.ConnCase, async: true

  import Ecto.Query

  alias Narada.{Accounts, Chat, Repo}
  alias Narada.Chat.{Room, RoomEvent, RoomMember}
  alias Narada.Sync.UserSyncEvent

  defp admin(), do: put_req_header(build_conn(), "authorization", "Bearer test-admin-key")

  defp put_member(room_id, subject, body, status) do
    admin() |> put("/admin/v1/rooms/#{room_id}/members/#{subject}", body) |> json_response(status)
  end

  defp delete_member(room_id, subject, body \\ %{}) do
    admin() |> delete("/admin/v1/rooms/#{room_id}/members/#{subject}", body)
  end

  defp make_room(kind, members) do
    key = "member-room-#{System.unique_integer([:positive])}"

    %{"data" => room} =
      admin()
      |> put("/admin/v1/rooms/by-key/#{key}", %{"kind" => kind, "members" => members})
      |> json_response(201)

    room
  end

  defp group,
    do: make_room("group", [%{"subject" => "root", "role" => "admin"}, %{"subject" => "pat"}])

  defp direct, do: make_room("direct", [%{"subject" => "a"}, %{"subject" => "b"}])

  defp fields(response), do: fields_by_name(response["error"]["details"]["fields"])

  defp events(room_id, type) do
    Repo.all(
      from e in RoomEvent, where: e.room_id == ^room_id and e.type == ^type, order_by: e.sequence
    )
  end

  test "PUT adds a member with 201, updates with 200, and keeps absent fields" do
    %{"id" => id} = group()

    assert %{
             "data" =>
               %{
                 "subject" => "new",
                 "role" => "member",
                 "send_blocked" => false,
                 "user_id" => uid
               } = added
           } =
             put_member(
               id,
               "new",
               %{"display_name" => "Newbie", "avatar_url" => "https://a.test/n.png"},
               201
             )

    assert added["display_name"] == "Newbie"
    assert_schema(added, "AdminMember")
    assert Chat.member?(id, uid)

    assert %{
             "data" => %{
               "role" => "admin",
               "display_name" => "Newbie",
               "avatar_url" => "https://a.test/n.png"
             }
           } =
             put_member(id, "new", %{"role" => "admin"}, 200)

    assert %{"data" => %{"display_name" => nil, "avatar_url" => "https://a.test/n.png"}} =
             put_member(id, "new", %{"display_name" => nil}, 200)

    assert %{"data" => %{"send_blocked" => true}} =
             put_member(id, "new", %{"send_blocked" => true}, 200)
  end

  test "a member added without display fields copies the user's" do
    %{"id" => id} = group()
    {:ok, user} = Accounts.ensure_user("copied")

    user
    |> Ecto.Changeset.change(display_name: "From Users", avatar_url: "https://u.test/c.png")
    |> Repo.update!()

    assert %{"data" => %{"display_name" => "From Users", "avatar_url" => "https://u.test/c.png"}} =
             put_member(id, "copied", %{}, 201)
  end

  test "a former member is added as a new epoch" do
    %{"id" => id} = group()
    assert delete_member(id, "pat") |> response(204)
    assert %{"data" => %{"user_id" => uid}} = put_member(id, "pat", %{}, 201)
    assert Chat.get_member(id, uid).generation == 2
  end

  test "member PUT validates the body and the room" do
    %{"id" => id} = group()

    assert %{"error" => %{"code" => "validation_failed"}} =
             resp = put_member(id, "pat", %{"role" => "owner"}, 422)

    assert Map.has_key?(fields(resp), "role")

    assert %{"error" => %{"code" => "validation_failed"}} =
             put_member(id, "pat", %{"display_name" => String.duplicate("x", 101)}, 422)

    assert %{"error" => %{"code" => "validation_failed"}} =
             put_member(id, "pat", %{"avatar_url" => "javascript:alert(1)"}, 422)

    assert %{"error" => %{"code" => "validation_failed"}} =
             put_member(id, String.duplicate("s", 256), %{}, 422)

    assert %{"error" => %{"code" => "room_not_found"}} =
             put_member(Ecto.UUID.generate(), "pat", %{}, 404)

    assert %{"error" => %{"code" => "room_not_found"}} = put_member("not-a-uuid", "pat", %{}, 404)
  end

  test "direct rooms: display fields and send_blocked change, nobody else joins, no admin" do
    %{"id" => id} = direct()

    assert %{"data" => %{"display_name" => "Aye", "send_blocked" => true}} =
             put_member(id, "a", %{"display_name" => "Aye", "send_blocked" => true}, 200)

    assert %{"error" => %{"code" => "direct_members_fixed"}} = put_member(id, "c", %{}, 409)
    assert {:error, :user_not_found} = Accounts.find_by_subject("c")

    {:ok, _outsider} = Accounts.ensure_user("c2")
    assert %{"error" => %{"code" => "direct_members_fixed"}} = put_member(id, "c2", %{}, 409)

    assert %{"error" => %{"code" => "validation_failed"}} =
             resp = put_member(id, "a", %{"role" => "admin"}, 422)

    assert Map.has_key?(fields(resp), "role")
  end

  test "member_limit on the 101st member" do
    members =
      for i <- 1..100,
          do: %{"subject" => "m#{i}", "role" => if(i == 1, do: "admin", else: "member")}

    %{"id" => id} = make_room("group", members)

    assert %{"error" => %{"code" => "member_limit"}} = put_member(id, "m101", %{}, 409)
    assert %{"data" => %{"role" => "admin"}} = put_member(id, "m2", %{"role" => "admin"}, 200)
  end

  test "last_admin on demotion and on removal" do
    %{"id" => id} = group()

    assert %{"error" => %{"code" => "last_admin"}} =
             put_member(id, "root", %{"role" => "member"}, 409)

    assert %{"error" => %{"code" => "last_admin"}} = json_response(delete_member(id, "root"), 409)

    assert %{"data" => %{"role" => "admin"}} = put_member(id, "pat", %{"role" => "admin"}, 200)
    assert %{"data" => %{"role" => "member"}} = put_member(id, "root", %{"role" => "member"}, 200)
    assert delete_member(id, "root") |> response(204)
  end

  test "DELETE is idempotent and answers 204 for a user who is not a member" do
    %{"id" => id} = group()
    {:ok, _} = Accounts.ensure_user("bystander")

    assert delete_member(id, "bystander") |> response(204) == ""
    assert delete_member(id, "pat") |> response(204) == ""
    assert delete_member(id, "pat") |> response(204) == ""
    {:ok, pat} = Accounts.find_by_subject("pat")
    refute Chat.member?(id, pat.id)

    assert %RoomMember{left_sequence: left} =
             Repo.get_by(RoomMember, room_id: id, user_id: pat.id)

    assert left > 0
  end

  test "DELETE for an unknown subject or room gives 404 and creates nothing" do
    %{"id" => id} = group()
    before = Repo.aggregate(Accounts.User, :count)

    assert %{"error" => %{"code" => "user_not_found"}} =
             json_response(delete_member(id, "nobody"), 404)

    assert Repo.aggregate(Accounts.User, :count) == before

    assert %{"error" => %{"code" => "room_not_found"}} =
             json_response(delete_member(Ecto.UUID.generate(), "pat"), 404)
  end

  test "DELETE validates the reason and the room kind" do
    %{"id" => id} = group()

    for reason <- ["", String.duplicate("x", 65), 12] do
      assert %{"error" => %{"code" => "validation_failed"}} =
               json_response(delete_member(id, "pat", %{"reason" => reason}), 422)
    end

    assert delete_member(id, "pat", %{"reason" => String.duplicate("x", 64)}) |> response(204)

    %{"id" => did} = direct()

    assert %{"error" => %{"code" => "direct_members_fixed"}} =
             json_response(delete_member(did, "a"), 409)
  end

  test "host removal writes membership.left with the reason, the system user as actor" do
    %{"id" => id} = group()
    {:ok, pat} = Accounts.find_by_subject("pat")
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.topic(id))

    assert delete_member(id, "pat", %{"reason" => "left the team"}) |> response(204)

    pat_id = pat.id

    assert [%RoomEvent{payload: payload, actor_id: actor}] = events(id, "membership.left")
    assert payload["room_id"] == id
    assert payload["user_id"] == pat_id
    assert payload["generation"] == 1
    assert payload["cause"] == "removed_by_host"
    assert payload["reason"] == "left the team"
    assert actor == Accounts.system_user_id()
    assert events(id, "membership.revoked") == []

    assert [%UserSyncEvent{payload: sync}] =
             Repo.all(
               from s in UserSyncEvent,
                 where: s.user_id == ^pat_id and s.type == "membership.left"
             )

    assert sync == %{"removed" => true, "generation" => 1, "cause" => "removed_by_host"}

    assert_receive {"room.event", %{type: "membership.left", payload: %{"user_id" => ^pat_id}}}
    refute_receive {"member.removed", _}, 50
    refute_receive {"member.added", _}, 50
    assert %Room{} = Repo.get!(Room, id)
  end

  test "host removal without a reason stores a null reason" do
    %{"id" => id} = group()
    assert delete_member(id, "pat") |> response(204)

    assert [%RoomEvent{payload: %{"cause" => "removed_by_host", "reason" => nil}}] =
             events(id, "membership.left")
  end
end
