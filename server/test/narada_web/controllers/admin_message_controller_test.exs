defmodule NaradaWeb.Admin.MessageControllerTest do
  use NaradaWeb.ConnCase, async: true

  alias Narada.{Accounts, Chat, Repo}
  alias Narada.Chat.{Message, RoomMember}

  defp admin(), do: put_req_header(build_conn(), "authorization", "Bearer test-admin-key")

  defp post_message(room_id, body) do
    admin() |> post("/admin/v1/rooms/#{room_id}/messages", body)
  end

  defp make_room do
    key = "msg-room-#{System.unique_integer([:positive])}"

    %{"data" => room} =
      admin()
      |> put("/admin/v1/rooms/by-key/#{key}", %{
        "kind" => "group",
        "members" => [%{"subject" => "root", "role" => "admin"}, %{"subject" => "pat"}]
      })
      |> json_response(201)

    room
  end

  defp unread(room_id, subject) do
    {:ok, user} = Accounts.find_by_subject(subject)
    Repo.get_by!(RoomMember, room_id: room_id, user_id: user.id).unread_count
  end

  defp op, do: %{"client_message_id" => Ecto.UUID.generate()}

  test "replay returns the same id with 200, and a changed body gives 422" do
    %{"id" => id} = make_room()
    req = Map.merge(op(), %{"body" => "hello"})

    assert %{"data" => %{"id" => mid}} = post_message(id, req) |> json_response(201)
    assert %{"data" => %{"id" => ^mid}} = post_message(id, req) |> json_response(200)

    assert %{"error" => %{"code" => "operation_conflict"}} =
             post_message(id, %{req | "body" => "changed"}) |> json_response(422)
  end

  test "a system message is sent by the system user" do
    %{"id" => id} = make_room()

    assert %{"data" => %{"sender_id" => sender, "type" => "system", "silent" => true}} =
             post_message(id, Map.put(op(), "body", "welcome")) |> json_response(201)

    assert sender == Accounts.system_user_id()
  end

  test "a non-silent system message raises unread counts" do
    %{"id" => id} = make_room()
    before = unread(id, "pat")
    root_before = unread(id, "root")

    post_message(id, Map.merge(op(), %{"body" => "hi", "silent" => false})) |> json_response(201)

    assert unread(id, "pat") == before + 1
    assert unread(id, "root") == root_before + 1
  end

  test "text without sender_subject gives 422 sender_required" do
    %{"id" => id} = make_room()

    assert %{"error" => %{"code" => "sender_required"}} =
             post_message(id, Map.merge(op(), %{"type" => "text", "body" => "x"}))
             |> json_response(422)
  end

  test "text from a member is posted under that user" do
    %{"id" => id} = make_room()

    assert %{"data" => %{"sender_id" => sender, "type" => "text", "silent" => false}} =
             post_message(
               id,
               Map.merge(op(), %{"type" => "text", "body" => "x", "sender_subject" => "pat"})
             )
             |> json_response(201)

    assert {:ok, %{id: ^sender}} = Accounts.find_by_subject("pat")
  end

  test "a non-member sender gives 422 and a suspended sender gives 409" do
    %{"id" => id} = make_room()
    req = Map.merge(op(), %{"type" => "custom", "custom" => %{"a" => 1}})

    assert %{"error" => %{"code" => "sender_not_member"}} =
             post_message(id, Map.put(req, "sender_subject", "stranger")) |> json_response(422)

    admin() |> post("/admin/v1/users/pat/suspend") |> json_response(200)

    assert %{"error" => %{"code" => "user_suspended"}} =
             post_message(id, Map.put(req, "sender_subject", "pat")) |> json_response(409)
  end

  test "an existing user who is no longer a member gives 422 sender_not_member" do
    %{"id" => id} = make_room()
    req = Map.merge(op(), %{"type" => "text", "body" => "x", "sender_subject" => "pat"})

    admin() |> delete("/admin/v1/rooms/#{id}/members/pat") |> response(:no_content)

    assert %{"error" => %{"code" => "sender_not_member"}} =
             post_message(id, req) |> json_response(422)
  end

  test "a frozen room still accepts server messages, even from a send_blocked member" do
    %{"id" => id} = make_room()

    admin()
    |> put("/admin/v1/rooms/#{id}/members/pat", %{"send_blocked" => true})
    |> json_response(200)

    Chat.get_room(id) |> freeze_room!()

    assert post_message(id, Map.put(op(), "body", "notice")) |> json_response(201)

    assert %{"data" => %{"id" => mid}} =
             post_message(
               id,
               Map.merge(op(), %{"type" => "text", "body" => "x", "sender_subject" => "pat"})
             )
             |> json_response(201)

    assert Repo.get!(Message, mid).body == "x"
  end

  test "an unknown room gives 404 room_not_found" do
    assert %{"error" => %{"code" => "room_not_found"}} =
             post_message(Ecto.UUID.generate(), op()) |> json_response(404)
  end

  test "a missing client_message_id gives 422 validation_failed" do
    %{"id" => id} = make_room()

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"fields" => fields}}} =
             post_message(id, %{"body" => "x"}) |> json_response(422)

    assert Map.has_key?(fields_by_name(fields), "client_message_id")
  end
end
