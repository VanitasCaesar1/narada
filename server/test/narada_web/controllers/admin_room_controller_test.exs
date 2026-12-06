defmodule NaradaWeb.Admin.RoomControllerTest do
  use NaradaWeb.ConnCase, async: true

  import Ecto.Query

  alias Narada.{Chat, Repo}
  alias Narada.Chat.{Room, RoomEvent, RoomMember}
  alias Narada.Sync.UserSyncEvent

  defp admin(), do: put_req_header(build_conn(), "authorization", "Bearer test-admin-key")

  defp upsert(key, body, status) do
    admin() |> put("/admin/v1/rooms/by-key/#{key}", body) |> json_response(status)
  end

  defp key, do: "room-#{System.unique_integer([:positive])}"

  defp group_body(extra \\ %{}) do
    Map.merge(
      %{
        "kind" => "group",
        "name" => "crew",
        "members" => [
          %{"subject" => "root", "role" => "admin", "display_name" => "Root"},
          %{"subject" => "pat"}
        ]
      },
      extra
    )
  end

  defp events(room_id) do
    Repo.all(from e in RoomEvent, where: e.room_id == ^room_id, order_by: e.sequence)
  end

  defp sync_rows(user_id, room_id, type) do
    Repo.all(
      from s in UserSyncEvent,
        where: s.user_id == ^user_id and s.room_id == ^room_id and s.type == ^type
    )
  end

  defp user_id(%{"members" => members}, subject) do
    Enum.find(members, &(&1["subject"] == subject))["user_id"]
  end

  defp fields(response), do: fields_by_name(response["error"]["details"]["fields"])

  test "an upsert is idempotent: 201 on create, 200 after" do
    k = key()
    assert %{"data" => created} = upsert(k, group_body(), 201)
    assert %{"data" => again} = upsert(k, group_body(), 200)
    assert created["id"] == again["id"]
    assert created["external_key"] == k
    assert created["kind"] == "group"
    assert created["name"] == "crew"
    assert created["frozen"] == false
    assert created["send_until"] == nil

    assert [%{"subject" => "pat", "role" => "member"}, %{"subject" => "root", "role" => "admin"}] =
             Enum.map(created["members"], &Map.take(&1, ["subject", "role"]))
             |> Enum.sort_by(& &1["subject"])

    root = Enum.find(created["members"], &(&1["subject"] == "root"))
    assert %{"display_name" => "Root", "avatar_url" => nil, "send_blocked" => false} = root
    Enum.each(created["members"], &assert_schema(&1, "AdminMember"))

    # `created_at` replaces `inserted_at`, and every timestamp has six fractional digits.
    assert created["created_at"] =~ ~r/\.\d{6}Z\z/
    assert_wire_timestamps(created)
  end

  test "a no-op upsert writes no event and allocates no sequence" do
    k = key()
    %{"data" => %{"id" => id}} = upsert(k, group_body(), 201)
    before_events = length(events(id))
    before_seq = Repo.get!(Room, id).high_water_sequence

    upsert(k, group_body(), 200)

    assert length(events(id)) == before_events
    assert Repo.get!(Room, id).high_water_sequence == before_seq
  end

  test "a name, frozen or send_until change writes room.updated with its payload" do
    k = key()
    %{"data" => %{"id" => id} = room} = upsert(k, group_body(), 201)
    root = user_id(room, "root")
    pat = user_id(room, "pat")
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.inbox_topic(pat))

    until = "2031-01-01T00:00:00Z"

    assert %{"data" => %{"name" => "renamed", "frozen" => true, "send_until" => sent}} =
             upsert(
               k,
               group_body(%{"name" => "renamed", "frozen" => true, "send_until" => until}),
               200
             )

    assert sent =~ "2031-01-01T00:00:00"

    assert [%RoomEvent{type: "room.updated", payload: payload, actor_id: actor}] =
             events(id) |> Enum.filter(&(&1.type == "room.updated"))

    assert actor == Narada.Accounts.system_user_id()

    assert %{
             "room_id" => ^id,
             "name" => "renamed",
             "frozen" => true,
             "send_until" => "2031-01-01T00:00:00.000000Z",
             "changed" => ["name", "frozen", "send_until"]
           } = payload

    for user <- [root, pat] do
      assert [_] = sync_rows(user, id, "room.updated")
    end

    assert_receive {"inbox.updated",
                    %{reason: "room.updated", room: %{id: ^id, policy: %{frozen: true}}}}

    upsert(k, group_body(%{"name" => nil}), 200)
    assert %{"changed" => ["name"], "name" => nil} = last_event(id, "room.updated").payload
  end

  defp last_event(room_id, type) do
    room_id |> events() |> Enum.filter(&(&1.type == type)) |> List.last()
  end

  test "a role change writes membership.updated, a send_blocked-only change writes no event" do
    k = key()
    %{"data" => %{"id" => id} = room} = upsert(k, group_body(), 201)
    pat = user_id(room, "pat")
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.inbox_topic(pat))

    body = fn member ->
      group_body(%{"members" => [%{"subject" => "root", "role" => "admin"}, member]})
    end

    upsert(k, body.(%{"subject" => "pat", "role" => "admin"}), 200)

    assert %{payload: %{"changed" => ["role"], "role" => "admin"}} =
             last_event(id, "membership.updated")

    assert [_] = sync_rows(pat, id, "membership.updated")
    assert_receive {"inbox.updated", %{reason: "membership.updated"}}

    # A `send_blocked` change alone writes no ledger event; the member still gets the sync
    # row and the inbox update.
    events_before = length(events(id))
    upsert(k, body.(%{"subject" => "pat", "send_blocked" => true}), 200)
    assert length(events(id)) == events_before
    assert Repo.get_by!(RoomMember, room_id: id, user_id: pat).send_blocked
    assert_receive {"inbox.updated", %{reason: "membership.updated"}}

    before = length(events(id))

    upsert(k, body.(%{"subject" => "pat", "role" => "member", "display_name" => "Patty"}), 200)

    new = events(id) |> Enum.drop(before) |> Enum.map(& &1.type)
    assert new == ["membership.updated", "membership.profile_updated"]

    assert %{payload: %{"changed" => ["role"], "room_id" => ^id}} =
             last_event(id, "membership.updated")

    assert %{payload: %{"display_name" => "Patty"}} = last_event(id, "membership.profile_updated")
  end

  test "membership.joined for an added member: event, sync rows and inbox reason" do
    k = key()
    %{"data" => %{"id" => id} = room} = upsert(k, group_body(), 201)
    root = user_id(room, "root")

    {:ok, new_user} = Narada.Accounts.ensure_user("new")
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.inbox_topic(new_user.id))

    %{"data" => updated} =
      upsert(k, group_body(%{"members" => [%{"subject" => "new"}]}), 200)

    new = user_id(updated, "new")
    system = Narada.Accounts.system_user_id()

    assert %{actor_id: ^system, payload: %{"user_id" => ^new, "room_id" => ^id}} =
             last_event(id, "membership.joined")

    assert_receive {"inbox.updated", %{reason: "membership.joined"}}

    assert [_] = sync_rows(new, id, "membership.joined")
    assert [_ | _] = sync_rows(root, id, "room.head")
  end

  test "an upsert whose second member fails validation writes nothing" do
    k = key()
    %{"data" => %{"id" => id}} = upsert(k, group_body(), 201)
    before = length(events(id))

    body =
      group_body(%{
        "name" => "should not apply",
        "members" => [
          %{"subject" => "late"},
          %{"subject" => "bad", "display_name" => String.duplicate("x", 101)}
        ]
      })

    assert %{"error" => %{"code" => "validation_failed"}} = resp = upsert(k, body, 422)
    assert Map.has_key?(fields(resp), "members.1.display_name")
    assert length(events(id)) == before
    assert Repo.get!(Room, id).name == "crew"
    assert {:error, :user_not_found} = Narada.Accounts.find_by_subject("late")

    k2 = key()
    upsert(k2, body, 422)
    assert Chat.get_room_by_external_key(k2) == nil
  end

  test "create validation gives 422 with details.fields" do
    two = [%{"subject" => "a"}, %{"subject" => "b"}]

    assert fields(upsert(key(), %{"kind" => "direct", "members" => [%{"subject" => "a"}]}, 422))
           |> Map.has_key?("members")

    assert fields(
             upsert(
               key(),
               %{"kind" => "direct", "members" => [%{"subject" => "a"}, %{"subject" => "a"}]},
               422
             )
           )
           |> Map.has_key?("members")

    assert fields(upsert(key(), %{"kind" => "group", "members" => []}, 422))
           |> Map.has_key?("members")

    assert fields(upsert(key(), group_body(%{"frozen" => nil}), 422)) |> Map.has_key?("frozen")

    assert fields(upsert(key(), %{"kind" => "group", "members" => two}, 422))
           |> Map.has_key?("members")

    assert fields(upsert(key(), %{"members" => two}, 422)) |> Map.has_key?("kind")
    assert fields(upsert(key(), %{"kind" => "group"}, 422)) |> Map.has_key?("members")
    assert fields(upsert("bad%20key", group_body(), 422)) |> Map.has_key?("external_key")

    assert fields(upsert(String.duplicate("k", 201), group_body(), 422))
           |> Map.has_key?("external_key")

    assert fields(upsert(key(), group_body(%{"name" => String.duplicate("n", 300)}), 422))
           |> Map.has_key?("name")

    assert fields(upsert(key(), group_body(%{"send_until" => "tomorrow"}), 422))
           |> Map.has_key?("send_until")

    assert fields(upsert(key(), group_body(%{"kind" => "channel"}), 422)) |> Map.has_key?("kind")

    bad = fn field, value ->
      group_body(%{"members" => [%{"subject" => "r", "role" => "admin", field => value}]})
    end

    assert fields(upsert(key(), bad.("display_name", String.duplicate("d", 101)), 422))
           |> Map.has_key?("members.0.display_name")

    assert fields(upsert(key(), bad.("avatar_url", "ftp://x.test/a.png"), 422))
           |> Map.has_key?("members.0.avatar_url")

    assert fields(upsert(key(), bad.("role", "owner"), 422)) |> Map.has_key?("members.0.role")

    direct_admin = %{
      "kind" => "direct",
      "members" => [%{"subject" => "a", "role" => "admin"}, %{"subject" => "b"}]
    }

    assert fields(upsert(key(), direct_admin, 422)) |> Map.has_key?("members.0.role")
  end

  test "an existing room with another kind gives 409 kind_mismatch" do
    k = key()
    upsert(k, group_body(), 201)

    assert %{"error" => %{"code" => "kind_mismatch"}} =
             upsert(
               k,
               %{
                 "kind" => "direct",
                 "members" => [%{"subject" => "root"}, %{"subject" => "pat"}]
               },
               409
             )
  end

  test "room_admin.members lists active members only" do
    k = key()

    %{"data" => %{"id" => id} = room} =
      upsert(
        k,
        group_body(%{
          "members" => [
            %{"subject" => "root", "role" => "admin"},
            %{"subject" => "pat"},
            %{"subject" => "gone"}
          ]
        }),
        201
      )

    assert user_id(room, "gone")

    admin() |> delete("/admin/v1/rooms/#{id}/members/gone") |> response(204)

    assert %{"data" => %{"members" => members}} = upsert(k, %{"name" => "x"}, 200)
    assert Enum.sort(Enum.map(members, & &1["subject"])) == ["pat", "root"]
  end

  test "direct rooms keep their two members" do
    k = key()
    body = %{"kind" => "direct", "members" => [%{"subject" => "a"}, %{"subject" => "b"}]}
    %{"data" => %{"id" => id, "kind" => "direct"}} = upsert(k, body, 201)

    assert %{"error" => %{"code" => "direct_members_fixed"}} =
             upsert(
               k,
               %{"kind" => "direct", "members" => [%{"subject" => "a"}, %{"subject" => "c"}]},
               409
             )

    assert %{"error" => %{"code" => "direct_members_fixed"}} =
             upsert(k, %{"members" => [%{"subject" => "a"}]}, 409)

    assert %{"data" => %{"members" => [_, _]}} =
             upsert(k, %{"kind" => "direct", "name" => "dm"}, 200)

    assert %{"data" => %{"members" => members}} =
             upsert(
               k,
               %{
                 "members" => [%{"subject" => "a", "display_name" => "Aye"}, %{"subject" => "b"}]
               },
               200
             )

    assert "Aye" == Enum.find(members, &(&1["subject"] == "a"))["display_name"]
    assert id
  end

  test "a group has at most 100 members" do
    members =
      for i <- 1..100,
          do: %{"subject" => "m#{i}", "role" => if(i == 1, do: "admin", else: "member")}

    k = key()

    %{"data" => %{"members" => created}} =
      upsert(k, %{"kind" => "group", "members" => members}, 201)

    assert length(created) == 100

    assert %{"error" => %{"code" => "member_limit"}} =
             upsert(k, %{"members" => [%{"subject" => "m101"}]}, 409)

    over = members ++ [%{"subject" => "m101"}]

    assert %{"error" => %{"code" => "member_limit"}} =
             upsert(key(), %{"kind" => "group", "members" => over}, 409)

    assert {:error, :user_not_found} = Narada.Accounts.find_by_subject("m101")
  end

  test "demoting the sole admin through the upsert gives 409 last_admin" do
    k = key()
    upsert(k, group_body(), 201)

    assert %{"error" => %{"code" => "last_admin"}} =
             upsert(k, %{"members" => [%{"subject" => "root", "role" => "member"}]}, 409)

    assert %{"data" => _} =
             upsert(
               k,
               %{
                 "members" => [
                   %{"subject" => "root", "role" => "member"},
                   %{"subject" => "pat", "role" => "admin"}
                 ]
               },
               200
             )
  end

  test "a former member added again starts a new epoch" do
    k = key()
    %{"data" => %{"id" => id}} = upsert(k, group_body(), 201)
    admin() |> delete("/admin/v1/rooms/#{id}/members/pat") |> response(204)

    assert %{"data" => %{"members" => members}} =
             upsert(k, %{"members" => [%{"subject" => "pat"}]}, 200)

    assert "pat" in Enum.map(members, & &1["subject"])
    pat = Narada.Accounts.find_by_subject("pat") |> elem(1)
    assert Chat.get_member(id, pat.id).generation == 2
  end
end
