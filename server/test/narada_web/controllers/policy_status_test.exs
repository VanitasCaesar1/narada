defmodule NaradaWeb.PolicyStatusTest do
  @moduledoc """
  The status table for Policy reasons: each reason gives its status and message on every
  path that can carry it. Not async, because the `not_permitted` rows set a Policy override.
  """
  use NaradaWeb.ConnCase, async: false
  alias Narada.Chat.MessageParams.Send

  import Ecto.Query, only: [from: 2]

  alias Narada.{Attachments, Chat, Repo, TestToken}
  alias Narada.Chat.{Message, RoomMember}

  # scenario name => the error code it must answer
  @write_reasons %{
    "not_permitted" => "not_permitted",
    "expired" => "send_window_closed",
    "send_blocked" => "send_blocked",
    "frozen" => "room_frozen"
  }

  describe "write actions answer 403 with the reason name" do
    test "send" do
      for {reason, code} <- @write_reasons do
        %{conn: conn, room: room} = scenario(reason)

        assert %{"error" => %{"code" => ^code, "status" => 403}} =
                 conn
                 |> post("/api/v1/rooms/#{room.id}/messages", %{
                   "body" => "x",
                   "client_message_id" => Ecto.UUID.generate()
                 })
                 |> json_response(403)
      end
    end

    test "edit, delete and reaction (mutation_error)" do
      for {reason, code} <- @write_reasons do
        %{conn: conn, room: room, message: message} = scenario(reason)
        base = "/api/v1/rooms/#{room.id}/messages/#{message.id}"

        assert_forbidden(
          patch(conn, base, %{
            "body" => "y",
            "expected_revision" => 1,
            "operation_id" => Ecto.UUID.generate()
          }),
          code
        )

        assert_forbidden(
          delete(conn, base, %{
            "expected_revision" => 1,
            "operation_id" => Ecto.UUID.generate()
          }),
          code
        )

        assert_forbidden(
          put(conn, base <> "/reaction", %{
            "emoji" => "👍",
            "present" => true,
            "operation_id" => Ecto.UUID.generate()
          }),
          code
        )
      end
    end

    test "upload allocation (AttachmentController)" do
      for {reason, code} <- @write_reasons do
        %{conn: conn, room: room} = scenario(reason)

        assert_forbidden(
          post(conn, "/api/v1/rooms/#{room.id}/uploads", %{"files" => [file_attrs()]}),
          code
        )
      end
    end

    test "attachment delete (AttachmentController)" do
      for {reason, code} <- @write_reasons do
        %{conn: conn, attachment: attachment} = attachment_scenario(reason)
        assert_forbidden(delete(conn, "/api/v1/attachments/#{attachment.id}"), code)
      end
    end
  end

  describe "preferences answer 403 not_permitted and ignore the write locks" do
    test "mute, archive and hide" do
      %{conn: conn, room: room} = scenario("frozen")

      assert %{"data" => %{"notifications_muted" => true}} =
               conn
               |> patch("/api/v1/rooms/#{room.id}/me", %{"notifications_muted" => true})
               |> json_response(200)

      assert %{"data" => %{"archived" => true}} =
               conn
               |> patch("/api/v1/rooms/#{room.id}/me", %{"archived" => true})
               |> json_response(200)

      assert %{"data" => %{"hidden" => true}} =
               conn |> post("/api/v1/rooms/#{room.id}/hide") |> json_response(200)

      %{conn: conn, room: room} = scenario(nil)

      put_overrides(%{
        "direct" => %{"member" => %{"mute" => false, "archive" => false, "hide_room" => false}}
      })

      assert_forbidden(
        patch(conn, "/api/v1/rooms/#{room.id}/me", %{"notifications_muted" => true}),
        "not_permitted"
      )

      assert_forbidden(
        patch(conn, "/api/v1/rooms/#{room.id}/me", %{"archived" => true}),
        "not_permitted"
      )

      assert_forbidden(post(conn, "/api/v1/rooms/#{room.id}/hide"), "not_permitted")
    end

    test "hide message answers the same code as the message:hide event" do
      %{conn: conn, room: room, message: message} = scenario(nil)
      path = "/api/v1/rooms/#{room.id}/messages/#{message.id}/hide"

      put_overrides(%{"direct" => %{"member" => %{"hide_message" => false}}})

      assert_forbidden(post(conn, path), "not_permitted")
    end
  end

  describe "group member removal" do
    test "a member without the permission gets 403 not_permitted, a stranger 404 room_not_found" do
      admin = Ecto.UUID.generate()
      member = Ecto.UUID.generate()
      other = Ecto.UUID.generate()
      room = group_room_fixture(admin, [member, other])

      assert_forbidden(
        delete(authed(member), "/api/v1/rooms/#{room.id}/members/#{other}"),
        "not_permitted"
      )

      assert_status(
        delete(authed(Ecto.UUID.generate()), "/api/v1/rooms/#{room.id}/members/#{other}"),
        404,
        "room_not_found"
      )

      assert authed(admin)
             |> delete("/api/v1/rooms/#{room.id}/members/#{other}")
             |> response(204) == ""
    end

    test "a direct room is 409 direct_members_fixed ahead of Policy" do
      user = Ecto.UUID.generate()
      peer = Ecto.UUID.generate()
      room = direct_room_fixture(user, peer)

      assert %{"error" => %{"code" => "direct_members_fixed"}} =
               authed(user)
               |> delete("/api/v1/rooms/#{room.id}/members/#{peer}")
               |> json_response(409)
    end
  end

  describe "message rules keep their own statuses" do
    test "message_deleted and system_message are 422, the windows are 403" do
      %{conn: conn, room: room, message: message} = scenario(nil)
      base = "/api/v1/rooms/#{room.id}/messages/#{message.id}"

      assert conn |> delete(base, op(1)) |> json_response(200)
      assert_status(delete(conn, base, op(1)), 422, "message_deleted")
      assert_status(patch(conn, base, Map.put(op(1), "body", "back")), 422, "message_deleted")

      %{conn: conn, room: room, message: message} = scenario(nil)
      base = "/api/v1/rooms/#{room.id}/messages/#{message.id}"
      age!(message, 3601)

      assert_status(delete(conn, base, op(1)), 403, "delete_window_closed")

      assert_status(
        patch(conn, base, Map.put(op(1), "body", "late")),
        403,
        "edit_window_closed"
      )

      %{conn: conn, room: room, user: user} = scenario(nil)

      {:ok, managed, :created} =
        Chat.send_server_message(room, user, %Send{body: "sys", silent: true, type: "system"})

      assert_status(
        patch(
          conn,
          "/api/v1/rooms/#{room.id}/messages/#{managed.id}",
          Map.put(op(1), "body", "z")
        ),
        422,
        "system_message"
      )
    end

    test "delete_window_closed is 403 on attachment delete" do
      %{conn: conn, attachment: attachment, message: message} = attachment_scenario(nil)
      age!(message, 3601)

      assert_forbidden(
        delete(conn, "/api/v1/attachments/#{attachment.id}"),
        "delete_window_closed"
      )
    end
  end

  # --- helpers ---

  defp op(revision),
    do: %{"expected_revision" => revision, "operation_id" => Ecto.UUID.generate()}

  defp assert_forbidden(conn, code), do: assert_status(conn, 403, code)

  defp assert_status(conn, status, code) do
    assert %{"error" => %{"code" => ^code, "status" => ^status}} = json_response(conn, status)
  end

  defp authed(user_id) do
    put_req_header(build_conn(), "authorization", "Bearer #{TestToken.sign(user_id)}")
  end

  # A direct room with a message from `user`, then the condition for `reason` applied.
  defp scenario(reason) do
    Application.delete_env(:narada, Narada.Policy)
    user = Ecto.UUID.generate()
    room = direct_room_fixture(user, Ecto.UUID.generate())
    {:ok, message} = Chat.send_message(room.id, user, %Send{body: "hello"})
    room = apply_reason(reason, room, user)
    %{conn: authed(user), room: room, message: message, user: user}
  end

  defp attachment_scenario(reason) do
    Application.delete_env(:narada, Narada.Policy)
    user = Ecto.UUID.generate()
    room = direct_room_fixture(user, Ecto.UUID.generate())

    allocation = verified_upload!(room.id, user)

    {:ok, message} = Chat.send_message(room.id, user, %Send{body: "with file"})

    {:ok, [attachment]} =
      Attachments.attach(message.id, user, [allocation.id], Ecto.UUID.generate())

    apply_reason(reason, room, user)
    %{conn: authed(user), room: room, message: message, attachment: attachment}
  end

  defp apply_reason(nil, room, _user), do: room
  defp apply_reason("frozen", room, _user), do: freeze_room!(room)

  defp apply_reason("send_blocked", room, user) do
    room.id
    |> Chat.get_member(user)
    |> RoomMember.changeset(%{send_blocked: true})
    |> Repo.update!()

    room
  end

  defp apply_reason("expired", room, _user) do
    past = DateTime.add(DateTime.utc_now(), -60, :second)
    room |> Ecto.Changeset.change(send_until: past) |> Repo.update!()
  end

  defp apply_reason("not_permitted", room, _user) do
    put_overrides(%{
      "direct" => %{
        "member" =>
          Map.new(~w(send react edit_own delete_own hide_message), fn action ->
            {action, false}
          end)
      }
    })

    room
  end

  defp put_overrides(overrides) do
    previous = Application.get_env(:narada, Narada.Policy)
    Application.put_env(:narada, Narada.Policy, overrides: overrides)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:narada, Narada.Policy, previous),
        else: Application.delete_env(:narada, Narada.Policy)
    end)
  end

  defp age!(%Message{id: id}, seconds) do
    Repo.update_all(
      from(m in Message, where: m.id == ^id),
      set: [inserted_at: DateTime.add(DateTime.utc_now(), -seconds, :second)]
    )
  end
end
