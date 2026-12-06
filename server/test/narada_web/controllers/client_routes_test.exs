defmodule NaradaWeb.ClientRoutesTest do
  use NaradaWeb.ConnCase, async: true
  alias Narada.Chat.MessageParams.Send

  alias Narada.{Accounts, Chat, TestToken}

  @system_user_id "00000000-0000-0000-0000-000000000001"

  defp authed(conn, user_id),
    do: put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")

  defp error_code(conn, status), do: json_response(conn, status)["error"]["code"]

  describe "malformed ids are unknown ids" do
    setup %{conn: conn} do
      user = Ecto.UUID.generate()
      other = Ecto.UUID.generate()
      key = "room-key-#{Ecto.UUID.generate()}"

      room =
        room_fixture(%{kind: "group", external_key: key}, [%{user_id: user, role: "admin"}, other])

      %{conn: authed(conn, user), user: user, other: other, room: room, key: key}
    end

    test "a non-UUID room id is room_not_found on every client room path", ctx do
      %{conn: conn} = ctx
      msg = Ecto.UUID.generate()

      for {verb, path, body} <- [
            {:get, "/rooms/nope", nil},
            {:patch, "/rooms/nope/me", %{"archived" => true}},
            {:post, "/rooms/nope/hide", %{}},
            {:post, "/rooms/nope/read", %{"message_id" => msg}},
            {:delete, "/rooms/nope/members/#{ctx.other}", nil},
            {:post, "/rooms/nope/messages", %{"body" => "x", "client_message_id" => msg}},
            {:get, "/rooms/nope/history", nil},
            {:get, "/rooms/nope/events?after_sequence=0", nil},
            {:get, "/rooms/nope/search", nil}
          ] do
        conn =
          dispatch(
            conn,
            @endpoint,
            verb |> to_string() |> String.upcase(),
            "/api/v1" <> path,
            body
          )

        assert error_code(conn, 404) == "room_not_found", "#{verb} #{path}"
      end
    end

    test "an external_key is not a room id, including hide and PATCH /me", ctx do
      %{conn: conn, key: key} = ctx

      assert error_code(get(conn, "/api/v1/rooms/#{key}"), 404) == "room_not_found"

      assert error_code(patch(conn, "/api/v1/rooms/#{key}/me", %{"archived" => true}), 404) ==
               "room_not_found"

      assert error_code(post(conn, "/api/v1/rooms/#{key}/hide"), 404) == "room_not_found"

      assert error_code(delete(conn, "/api/v1/rooms/#{key}/members/#{ctx.other}"), 404) ==
               "room_not_found"
    end

    test "an upper-case room id is refused", ctx do
      assert error_code(get(ctx.conn, "/api/v1/rooms/#{String.upcase(ctx.room.id)}"), 404) ==
               "room_not_found"
    end

    test "a non-UUID id is its own not_found code on the other resources", ctx do
      %{conn: conn} = ctx

      assert error_code(post(conn, "/api/v1/messages/nope/reports", %{}), 404) ==
               "message_not_found"

      assert error_code(post(conn, "/api/v1/uploads/nope/complete"), 404) == "upload_not_found"

      assert error_code(get(conn, "/api/v1/attachments/nope/download"), 404) ==
               "attachment_not_found"

      assert error_code(delete(conn, "/api/v1/attachments/nope"), 404) == "attachment_not_found"

      assert error_code(
               post(conn, "/api/v1/messages/nope/attachments", %{
                 "upload_session_ids" => [Ecto.UUID.generate()],
                 "operation_id" => Ecto.UUID.generate()
               }),
               404
             ) == "message_not_found"
    end

    test "a non-UUID member id is user_not_found, a non-UUID message id on read is message_not_found",
         ctx do
      %{conn: conn, room: room} = ctx

      assert error_code(delete(conn, "/api/v1/rooms/#{room.id}/members/nope"), 404) ==
               "user_not_found"

      for body <- [%{}, %{"message_id" => "nope"}, %{"message_id" => 5}, %{"message_id" => nil}] do
        assert error_code(post(conn, "/api/v1/rooms/#{room.id}/read", body), 404) ==
                 "message_not_found"
      end
    end

    test "a malformed search around_message_id is message_not_found", ctx do
      conn = get(ctx.conn, "/api/v1/rooms/#{ctx.room.id}/search?around_message_id=nope")
      assert error_code(conn, 404) == "message_not_found"
    end
  end

  describe "PATCH /rooms/:room_id/me" do
    setup %{conn: conn} do
      user = Ecto.UUID.generate()
      peer = Ecto.UUID.generate()
      room = direct_room_fixture(user, peer)
      %{conn: authed(conn, user), user: user, room: room}
    end

    defp reason(conn), do: json_response(conn, 400)["error"]["details"]["reason"]

    test "one key returns both preferences", ctx do
      data =
        ctx.conn
        |> patch("/api/v1/rooms/#{ctx.room.id}/me", %{"notifications_muted" => true})
        |> assert_response(200, "MemberPreferences")

      assert data == %{"notifications_muted" => true, "archived" => false}
      assert Chat.get_member(ctx.room.id, ctx.user).notifications_muted
    end

    test "both keys apply together and send one inbox.updated with reason archive.updated",
         ctx do
      Phoenix.PubSub.subscribe(Narada.PubSub, Chat.inbox_topic(ctx.user))

      data =
        ctx.conn
        |> patch("/api/v1/rooms/#{ctx.room.id}/me", %{
          "notifications_muted" => true,
          "archived" => true
        })
        |> assert_response(200, "MemberPreferences")

      assert data == %{"notifications_muted" => true, "archived" => true}

      assert_receive {"inbox.updated", %{reason: "archive.updated", room: room}}
      assert room.notifications_muted and room.archived
      refute_receive {"inbox.updated", _}, 50
    end

    test "unarchiving clears the flag", ctx do
      patch(ctx.conn, "/api/v1/rooms/#{ctx.room.id}/me", %{"archived" => true})

      data =
        ctx.conn
        |> patch("/api/v1/rooms/#{ctx.room.id}/me", %{"archived" => false})
        |> assert_response(200, "MemberPreferences")

      assert data["archived"] == false
    end

    test "an empty body, a string boolean, null and an unknown key are invalid_preferences",
         ctx do
      path = "/api/v1/rooms/#{ctx.room.id}/me"

      for body <- [
            %{},
            %{"archived" => "true"},
            %{"archived" => 1},
            %{"archived" => nil},
            %{"archived" => true, "extra" => true},
            %{"muted" => true}
          ] do
        conn = patch(ctx.conn, path, body)
        assert error_code(conn, 400) == "invalid_request"
        assert reason(conn) == "invalid_preferences", inspect(body)
      end

      member = Chat.get_member(ctx.room.id, ctx.user)
      refute member.notifications_muted
      assert is_nil(member.archived_at)
    end
  end

  describe "inbox" do
    setup %{conn: conn} do
      user = Ecto.UUID.generate()
      a = direct_room_fixture(user, Ecto.UUID.generate())
      b = direct_room_fixture(user, Ecto.UUID.generate())
      Chat.update_member_preferences(b.id, user, %{archived: true})
      %{conn: authed(conn, user), a: a, b: b}
    end

    test "?archived selects the archived rooms", ctx do
      ids = fn path ->
        ctx.conn |> get(path) |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["id"])
      end

      assert ids.("/api/v1/inbox") == [ctx.a.id]
      assert ids.("/api/v1/inbox?archived=false") == [ctx.a.id]
      assert ids.("/api/v1/inbox?archived=true") == [ctx.b.id]
    end

    test "?archived=maybe is invalid_filter", ctx do
      for value <- ["maybe", "1", "TRUE", ""] do
        conn = get(ctx.conn, "/api/v1/inbox?archived=#{value}")
        assert error_code(conn, 400) == "invalid_request"
        assert reason(conn) == "invalid_filter"
      end
    end

    test "the old archived path is gone", ctx do
      assert error_code(get(ctx.conn, "/api/v1/inbox/archived"), 404) == "not_found"
    end
  end

  describe "history" do
    test "the short cursor names are invalid_cursor", %{conn: conn} do
      user = Ecto.UUID.generate()
      room = direct_room_fixture(user, Ecto.UUID.generate())
      conn = authed(conn, user)

      for key <- ~w(before after around) do
        res = get(conn, "/api/v1/rooms/#{room.id}/history?#{key}=1")
        assert error_code(res, 400) == "invalid_request"
        assert json_response(res, 400)["error"]["details"]["reason"] == "invalid_cursor"
      end

      assert %{"data" => _} =
               conn
               |> get("/api/v1/rooms/#{room.id}/history?before_sequence=1")
               |> json_response(200)
    end
  end

  describe "member removal" do
    test "answers 204 for a removal and for leaving", %{conn: conn} do
      admin = Ecto.UUID.generate()
      one = Ecto.UUID.generate()
      two = Ecto.UUID.generate()
      room = group_room_fixture(admin, [one, two])

      assert conn
             |> authed(admin)
             |> delete("/api/v1/rooms/#{room.id}/members/#{one}")
             |> response(204) == ""

      assert conn
             |> authed(two)
             |> delete("/api/v1/rooms/#{room.id}/members/#{two}")
             |> response(204) == ""

      refute Chat.member?(room.id, one)
      refute Chat.member?(room.id, two)
    end
  end

  describe "GET /users" do
    setup %{conn: conn} do
      me = Ecto.UUID.generate()
      mate = Ecto.UUID.generate()
      stranger = Ecto.UUID.generate()
      ensure_user!(stranger)
      room = group_room_fixture(me, [mate])
      %{conn: authed(conn, me), me: me, mate: mate, stranger: stranger, room: room}
    end

    defp ids(conn),
      do: conn |> json_response(200) |> Map.fetch!("data") |> Enum.map(& &1["user_id"])

    defp users_path(ids), do: "/api/v1/users?ids=" <> Enum.join(ids, ",")

    test "returns the caller, a co-member and the system user, and leaves out others", ctx do
      conn = get(ctx.conn, users_path([ctx.me, ctx.mate, @system_user_id, ctx.stranger]))
      assert Enum.sort(ids(conn)) == Enum.sort([ctx.me, ctx.mate, @system_user_id])

      [user | _] = conn.resp_body |> Jason.decode!() |> Map.fetch!("data")
      assert_schema(user, "User")
    end

    test "an unknown id looks like an unrelated one", ctx do
      conn = get(ctx.conn, users_path([Ecto.UUID.generate(), ctx.mate]))
      assert ids(conn) == [ctx.mate]
    end

    test "duplicates are removed", ctx do
      conn = get(ctx.conn, users_path([ctx.mate, ctx.mate]))
      assert ids(conn) == [ctx.mate]
    end

    test "a former co-member can still be looked up", ctx do
      assert {:ok, :removed} = Chat.remove_member_by_admin(ctx.room.id, ctx.mate, "removed")
      assert ids(get(ctx.conn, users_path([ctx.mate]))) == [ctx.mate]
    end

    test "a user who joined after the other member left can look that member up", ctx do
      newcomer = Ecto.UUID.generate()
      ensure_user!(newcomer)
      assert {:ok, :removed} = Chat.remove_member_by_admin(ctx.room.id, ctx.mate, "removed")
      assert {:ok, _member} = Chat.ensure_member(ctx.room, %{user_id: newcomer, role: "member"})

      assert ids(get(authed(ctx.conn, newcomer), users_path([ctx.mate]))) == [ctx.mate]
      assert ids(get(authed(ctx.conn, ctx.stranger), users_path([ctx.mate]))) == []
    end

    test "display_name and avatar_url come from users", ctx do
      user = Accounts.get_user(ctx.mate)

      user
      |> Ecto.Changeset.change(display_name: "Mia", avatar_url: "https://a.test/m.png")
      |> Narada.Repo.update!()

      [data] = ctx.conn |> get(users_path([ctx.mate])) |> json_response(200) |> Map.fetch!("data")
      assert %{"display_name" => "Mia", "avatar_url" => "https://a.test/m.png"} = data
    end

    test "missing, empty, malformed and more than 100 ids are invalid_user_ids", ctx do
      too_many = for _ <- 1..101, do: Ecto.UUID.generate()

      for path <- [
            "/api/v1/users",
            "/api/v1/users?ids=",
            "/api/v1/users?ids=nope",
            "/api/v1/users?ids=#{ctx.mate},",
            "/api/v1/users?ids=#{String.upcase(ctx.mate)}",
            users_path(too_many)
          ] do
        conn = get(ctx.conn, path)
        assert error_code(conn, 400) == "invalid_request", path
        assert json_response(conn, 400)["error"]["details"]["reason"] == "invalid_user_ids"
      end

      assert length(ids(get(ctx.conn, users_path(for(_ <- 1..100, do: ctx.mate))))) == 1
    end
  end

  describe "moved routes answer with the documented status and schema" do
    test "show, read, hide and report", %{conn: conn} do
      user = Ecto.UUID.generate()
      peer = Ecto.UUID.generate()
      room = direct_room_fixture(user, peer)

      {:ok, message} =
        Chat.send_message(room.id, peer, %Send{
          body: "hi",
          client_message_id: Ecto.UUID.generate()
        })

      conn = authed(conn, user)

      conn |> get("/api/v1/rooms/#{room.id}") |> assert_response(200, "Room")

      conn
      |> post("/api/v1/rooms/#{room.id}/read", %{"message_id" => message.id})
      |> assert_response(200, "ReadState")

      conn
      |> post("/api/v1/messages/#{message.id}/reports", %{"reason" => "abuse"})
      |> assert_response(201, "Report")

      assert %{"data" => %{"hidden" => true}} =
               conn |> post("/api/v1/rooms/#{room.id}/hide") |> json_response(200)
    end
  end
end
