defmodule NaradaWeb.ErrorCatalogTest do
  @moduledoc """
  One error catalog, one error object: the generated docs match the catalog, the reason table is
  total, every reason literal in `lib/` is accounted for, and both transports render the same
  object. Not async: two tests change application config.
  """
  use NaradaWeb.ChannelCase, async: false
  alias Narada.Chat.MessageParams.Send
  import Plug.Conn, only: [put_req_header: 3, get_resp_header: 2]
  import Phoenix.ConnTest, except: [connect: 2, connect: 3]

  alias Narada.{Attachments, Chat, RateLimit, TestToken}
  alias NaradaWeb.{ErrorCodes, ErrorJSON, UserSocket}

  @moduletag :capture_log

  @docs Path.expand("../../../docs/protocol", __DIR__)

  # Section 2: reasons that never reach a client, so they are not in the table.
  @allow_listed ~w(exists bad_digest invalid expired already_member invalid_state
                   operation_corrupt sync_append_failed object_missing no_jwks token_expired
                   token_not_yet_valid missing_claim http_status)a

  @phoenix_codes ~w(not_found not_acceptable payload_too_large unsupported_media_type)a

  describe "generated docs" do
    test "errors.md and errors.json equal the generator output" do
      md = File.read!(Path.join(@docs, "errors.md"))
      {expected_md, expected_json} = Mix.Tasks.Narada.Gen.Errors.render(md)

      assert md == expected_md, "run `mix narada.gen.errors` from server/"
      assert File.read!(Path.join(@docs, "errors.json")) == expected_json
    end

    test "errors.json holds exactly the catalog" do
      records = @docs |> Path.join("errors.json") |> File.read!() |> Jason.decode!()

      assert Enum.map(records, & &1["code"]) == Enum.map(ErrorCodes.codes(), &Atom.to_string/1)

      for %{"code" => code, "status" => status, "client_action" => action} = record <- records do
        atom = String.to_existing_atom(code)
        assert status == ErrorCodes.status(atom)
        assert action == Atom.to_string(ErrorCodes.action(atom))
        assert String.to_existing_atom(action) in ErrorCodes.actions()
        assert record["message"] == ErrorCodes.message(atom)
        assert is_binary(record["meaning"]) and record["meaning"] != ""
      end
    end

    test "a code's client action follows its status class unless the table says otherwise" do
      assert ErrorCodes.action(:rate_limited) == :retry_after
      assert ErrorCodes.action(:internal) == :retry_backoff
      assert ErrorCodes.action(:unauthorized) == :reauthenticate
      assert ErrorCodes.action(:cursor_below_floor) == :resync
      assert ErrorCodes.action(:stale_revision) == :refetch
      assert ErrorCodes.action(:room_frozen) == :give_up
    end
  end

  describe "reason table" do
    test "every entry names a catalog code" do
      for {key, code, _details} <- ErrorCodes.reasons() do
        assert ErrorCodes.known?(code), "#{inspect(key)} names #{inspect(code)}"
      end
    end

    test "every client code is reachable from some entry" do
      reachable = Enum.map(ErrorCodes.reasons(), &elem(&1, 1))

      admin_only =
        Enum.map(ErrorCodes.admin_reasons(), &elem(ErrorCodes.from_reason(&1, :admin), 0))

      unreachable =
        ErrorCodes.codes() -- (reachable ++ admin_only ++ @phoenix_codes ++ [:internal])

      assert unreachable == []
    end

    test "from_reason/1 gives the table's code and details" do
      assert {:room_not_found, %{}} = ErrorCodes.from_reason(:not_member)
      assert {:user_not_found, %{}} = ErrorCodes.from_reason(:target_not_member)

      assert {:stale_revision, %{current_revision: 4}} =
               ErrorCodes.from_reason({:stale_revision, 4})

      assert {:cursor_below_floor, %{floor_sequence: 3}} =
               ErrorCodes.from_reason({:history_floor, 3})

      assert {:cursor_below_floor, %{floor_sequence: 3}} =
               ErrorCodes.from_reason({:event_floor, 3})

      assert {:cursor_after_high_water, %{high_water_sequence: 9}} =
               ErrorCodes.from_reason({:after_high_water, 9})

      assert {:member_limit, %{max_members: 100}} = ErrorCodes.from_reason({:member_limit, 100})
      assert {:file_too_large, %{max_bytes: 5}} = ErrorCodes.from_reason({:file_too_large, 5})

      assert {:version_conflict, %{intent: "dnd", intent_version: 1}} =
               ErrorCodes.from_reason({:version_conflict, "dnd", 1})

      assert {:invalid_request, %{reason: "invalid_cursor"}} =
               ErrorCodes.from_reason(:invalid_cursor)

      assert {:unauthorized, %{}} = ErrorCodes.from_reason(:invalid_issuer)
      assert {:auth_unavailable, %{}} = ErrorCodes.from_reason(:auth_not_configured)
      assert {:message_not_found, %{}} = ErrorCodes.from_reason(:invalid_around_message)
      assert {:direct_members_fixed, %{}} = ErrorCodes.from_reason(:not_group)
      assert {:rate_limited, %{retry_after: seconds}} = ErrorCodes.from_reason(:rate_limited)
      assert seconds in 1..60
    end

    test "admin-only reasons map to themselves only through the admin scope" do
      for reason <- ErrorCodes.admin_reasons() do
        assert {^reason, %{}} = ErrorCodes.from_reason(reason, :admin)
        assert {:internal, %{}} = ErrorCodes.from_reason(reason)
      end
    end

    test "from_reason/1 is internal and never raises for terms outside the table" do
      terms = [
        :nonsense,
        nil,
        "string",
        42,
        {:weird, 1},
        {:stale_revision, 1, 2},
        {:error, :x},
        %{a: 1},
        [],
        :operation_corrupt,
        :sync_append_failed,
        :object_missing,
        :not_found
      ]

      for term <- terms, do: assert({:internal, %{}} = ErrorCodes.from_reason(term))
    end
  end

  describe "reason literal scan" do
    test "every reason literal in lib/ is in the table, the admin list or the allow-list" do
      table = ErrorCodes.reasons()
      table_atoms = for {key, _, _} <- table, is_atom(key), do: key
      table_tags = for {{tag, size}, _, _} <- table, is_atom(tag), is_integer(size), do: tag
      known = table_atoms ++ table_tags ++ ErrorCodes.admin_reasons() ++ @allow_listed

      atom_patterns = [
        ~r/\{:error, :([a-z_]+)/,
        ~r/rollback\(:([a-z_]+)\)/,
        ~r/\|\| :([a-z_]+)/
      ]

      tuple_patterns = [~r/\{:error, \{:([a-z_]+),/, ~r/rollback\(\{:([a-z_]+),/]

      unknown =
        for dir <- ["lib/narada", "lib/narada_web"],
            file <- Path.wildcard(Path.join(dir, "**/*.ex")),
            {line, number} <- file |> File.read!() |> String.split("\n") |> Enum.with_index(1),
            not String.starts_with?(String.trim(line), "#"),
            pattern <- atom_patterns ++ tuple_patterns,
            [_, name] <- Regex.scan(pattern, line),
            String.to_atom(name) not in known do
          "#{file}:#{number} :#{name}"
        end

      assert unknown == []
    end
  end

  describe "one object per status over HTTP" do
    setup do
      user = Ecto.UUID.generate()
      peer = Ecto.UUID.generate()
      room = direct_room_fixture(user, peer)

      %{user: user, peer: peer, room: room, conn: authed(user)}
    end

    test "400 invalid_request", %{conn: conn, room: room} do
      body = conn |> get("/api/v1/rooms/#{room.id}/history?limit=abc") |> json_response(400)
      assert_object(body, "invalid_request", 400, %{"reason" => "invalid_limit"})
    end

    test "401 unauthorized" do
      body = build_conn() |> get("/api/v1/inbox") |> json_response(401)
      assert_object(body, "unauthorized", 401, %{})
    end

    test "403 forbidden", %{conn: conn, peer: peer, room: room} do
      {:ok, message} = Chat.send_message(room.id, peer, %Send{body: "theirs"})

      body =
        conn
        |> patch("/api/v1/rooms/#{room.id}/messages/#{message.id}", %{
          "body" => "mine",
          "expected_revision" => 1,
          "operation_id" => Ecto.UUID.generate()
        })
        |> json_response(403)

      assert_object(body, "forbidden", 403, %{})
    end

    test "404 room_not_found", %{conn: conn} do
      body = conn |> get("/api/v1/rooms/#{Ecto.UUID.generate()}") |> json_response(404)
      assert_object(body, "room_not_found", 404, %{})
    end

    test "409 stale_revision with details", %{conn: conn, user: user, room: room} do
      {:ok, message} = Chat.send_message(room.id, user, %Send{body: "mine"})

      body =
        conn
        |> patch("/api/v1/rooms/#{room.id}/messages/#{message.id}", %{
          "body" => "edit",
          "expected_revision" => 7,
          "operation_id" => Ecto.UUID.generate()
        })
        |> json_response(409)

      assert_object(body, "stale_revision", 409, %{"current_revision" => 1})
    end

    test "422 validation_failed with fields", %{conn: conn, room: room} do
      body =
        conn
        |> post("/api/v1/rooms/#{room.id}/messages", %{
          "body" => String.duplicate("x", 10_001),
          "client_message_id" => Ecto.UUID.generate()
        })
        |> json_response(422)

      assert %{"code" => "validation_failed", "status" => 422} = body["error"]
      assert [%{"field" => "body", "code" => "too_long", "limit" => 10_000}] = fields(body)
    end

    test "429 rate_limited carries Retry-After", %{conn: conn, user: user, room: room} do
      for _ <- 1..41, do: RateLimit.check(user, :send)

      conn =
        post(conn, "/api/v1/rooms/#{room.id}/messages", %{
          "body" => "x",
          "client_message_id" => Ecto.UUID.generate()
        })

      body = json_response(conn, 429)
      assert %{"retry_after" => seconds} = body["error"]["details"]
      assert_object(body, "rate_limited", 429, %{"retry_after" => seconds})
      assert get_resp_header(conn, "retry-after") == [Integer.to_string(seconds)]
    end

    test "503 auth_unavailable when authentication is not configured", %{user: user} do
      token = TestToken.sign(user)
      previous = Application.get_env(:narada, Narada.Auth)
      Application.put_env(:narada, Narada.Auth, Keyword.put(previous, :mode, nil))
      on_exit(fn -> Application.put_env(:narada, Narada.Auth, previous) end)

      body =
        build_conn()
        |> put_req_header("authorization", "Bearer " <> token)
        |> get("/api/v1/inbox")

      assert get_resp_header(body, "retry-after") == ["5"]
      assert_object(json_response(body, 503), "auth_unavailable", 503, %{})
    end
  end

  describe "errors Phoenix renders" do
    test "an unknown route is not_found" do
      assert_object(build_conn() |> get("/nope") |> json_response(404), "not_found", 404, %{})
    end

    test "an unparsable JSON body is invalid_request with empty details", %{} do
      conn =
        build_conn()
        |> put_req_header("content-type", "application/json")

      assert {400, _headers, body} =
               assert_error_sent(400, fn -> post(conn, "/api/v1/inbox", "{not json") end)

      assert_object(Jason.decode!(body), "invalid_request", 400, %{})
    end

    test "a form-encoded body is unsupported_media_type" do
      conn = put_req_header(build_conn(), "content-type", "application/x-www-form-urlencoded")

      assert {415, _headers, body} =
               assert_error_sent(415, fn -> post(conn, "/api/v1/inbox", "a=b") end)

      assert_object(Jason.decode!(body), "unsupported_media_type", 415, %{})
    end

    test "a body over 1,000,000 bytes is payload_too_large" do
      conn = put_req_header(build_conn(), "content-type", "application/json")
      big = ~s({"a":") <> String.duplicate("x", 1_000_000) <> ~s("})

      assert {413, _headers, body} =
               assert_error_sent(413, fn -> post(conn, "/api/v1/inbox", big) end)

      assert_object(Jason.decode!(body), "payload_too_large", 413, %{})
    end

    test "a _method field does not override the HTTP method" do
      conn = put_req_header(build_conn(), "content-type", "application/json")

      body =
        conn |> post("/api/v1/devices/current", ~s({"_method":"DELETE"})) |> json_response(404)

      assert_object(body, "not_found", 404, %{})
    end

    test "requests without a body or content type still work" do
      assert %{"ok" => true} = build_conn() |> get("/health") |> json_response(200)
    end

    test "a client that does not accept JSON gets not_acceptable" do
      conn = put_req_header(authed(Ecto.UUID.generate()), "accept", "text/html")

      assert {406, _headers, body} = assert_error_sent(406, fn -> get(conn, "/api/v1/inbox") end)
      assert_object(Jason.decode!(body), "not_acceptable", 406, %{})
    end

    test "render/2 maps the other statuses" do
      assert %{error: %{code: "payload_too_large", status: 413}} =
               ErrorJSON.render("413.json", %{})

      assert %{error: %{code: "unsupported_media_type", status: 415}} =
               ErrorJSON.render("415.json", %{})

      assert %{error: %{code: "invalid_request", status: 410}} = ErrorJSON.render("410.json", %{})
      assert %{error: %{code: "internal", status: 500}} = ErrorJSON.render("500.json", %{})
      assert %{error: %{code: "internal", status: 502}} = ErrorJSON.render("502.json", %{})
    end
  end

  describe "CUJ 2: one code path for HTTP and the socket" do
    test "a frozen room is the same error object on both" do
      user = Ecto.UUID.generate()
      room = user |> direct_room_fixture(Ecto.UUID.generate()) |> freeze_room!()

      http =
        authed(user)
        |> post("/api/v1/rooms/#{room.id}/messages", %{
          "body" => "x",
          "client_message_id" => Ecto.UUID.generate()
        })
        |> json_response(403)

      assert http == %{
               "error" => %{
                 "code" => "room_frozen",
                 "message" => "The room is read-only.",
                 "status" => 403,
                 "details" => %{}
               }
             }

      {:ok, socket} = connect(UserSocket, %{}, socket_params(user))
      {:ok, _, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})

      ref =
        push(socket, "message:send", %{"body" => "x", "client_message_id" => Ecto.UUID.generate()})

      assert_reply ref, :error, reply, 5_000

      assert wire(reply) == http["error"]
    end
  end

  describe "non-members and targets" do
    setup do
      admin = Ecto.UUID.generate()
      member = Ecto.UUID.generate()
      stranger = Ecto.UUID.generate()
      room = group_room_fixture(admin, [member])
      {:ok, message} = Chat.send_message(room.id, member, %Send{body: "hello"})
      %{admin: admin, member: member, stranger: stranger, room: room, message: message}
    end

    test "a non-member's read, send and member removal are room_not_found", ctx do
      conn = authed(ctx.stranger)

      read = post(conn, "/api/v1/rooms/#{ctx.room.id}/read", %{"message_id" => ctx.message.id})
      assert_object(json_response(read, 404), "room_not_found", 404, %{})

      send =
        post(conn, "/api/v1/rooms/#{ctx.room.id}/messages", %{
          "body" => "x",
          "client_message_id" => Ecto.UUID.generate()
        })

      assert_object(json_response(send, 404), "room_not_found", 404, %{})

      remove = delete(conn, "/api/v1/rooms/#{ctx.room.id}/members/#{ctx.member}")
      assert_object(json_response(remove, 404), "room_not_found", 404, %{})
    end

    test "a non-member removing a user who is not a member still gets room_not_found", ctx do
      remove =
        delete(
          authed(ctx.stranger),
          "/api/v1/rooms/#{ctx.room.id}/members/#{Ecto.UUID.generate()}"
        )

      assert_object(json_response(remove, 404), "room_not_found", 404, %{})
    end

    test "a member removing a user who is not a member gets user_not_found", ctx do
      remove = delete(authed(ctx.admin), "/api/v1/rooms/#{ctx.room.id}/members/#{ctx.stranger}")
      assert_object(json_response(remove, 404), "user_not_found", 404, %{})
    end

    test "a receipt for a message in another room is message_not_found", ctx do
      other = group_room_fixture(ctx.member, [ctx.admin])
      {:ok, foreign} = Chat.send_message(other.id, ctx.admin, %Send{body: "elsewhere"})

      read =
        post(authed(ctx.member), "/api/v1/rooms/#{ctx.room.id}/read", %{
          "message_id" => foreign.id
        })

      assert_object(json_response(read, 404), "message_not_found", 404, %{})
    end

    test "a malformed or numeric body message_id is message_not_found, not a CastError", ctx do
      for bad <- ["not-a-uuid", 12_345, nil] do
        read =
          post(authed(ctx.member), "/api/v1/rooms/#{ctx.room.id}/read", %{"message_id" => bad})

        assert_object(json_response(read, 404), "message_not_found", 404, %{})
      end
    end

    test "a room id that is not a UUID in member removal is room_not_found, not a CastError",
         ctx do
      assert {:error, :room_not_found} = Chat.remove_member("not-a-uuid", ctx.admin, ctx.member)

      remove = delete(authed(ctx.admin), "/api/v1/rooms/not-a-uuid/members/#{ctx.member}")
      assert_object(json_response(remove, 404), "room_not_found", 404, %{})
    end
  end

  describe "attachments" do
    setup do
      owner = Ecto.UUID.generate()
      other = Ecto.UUID.generate()
      room = direct_room_fixture(owner, other)
      %{owner: owner, other: other, room: room}
    end

    test "deleting another user's attachment is attachment_not_found", ctx do
      allocation = verified_upload!(ctx.room.id, ctx.owner)
      {:ok, message} = Chat.send_message(ctx.room.id, ctx.owner, %Send{body: "file"})

      {:ok, [attachment]} =
        Attachments.attach(message.id, ctx.owner, [allocation.id], Ecto.UUID.generate())

      conn = delete(authed(ctx.other), "/api/v1/attachments/#{attachment.id}")
      assert_object(json_response(conn, 404), "attachment_not_found", 404, %{})
    end

    test "attaching to another user's message is message_not_found", ctx do
      allocation = verified_upload!(ctx.room.id, ctx.owner)
      {:ok, theirs} = Chat.send_message(ctx.room.id, ctx.other, %Send{body: "theirs"})

      conn =
        post(authed(ctx.owner), "/api/v1/messages/#{theirs.id}/attachments", %{
          "upload_session_ids" => [allocation.id],
          "operation_id" => Ecto.UUID.generate()
        })

      assert_object(json_response(conn, 404), "message_not_found", 404, %{})
    end

    test "attach names a reason for every malformed input", ctx do
      allocation = verified_upload!(ctx.room.id, ctx.owner)
      {:ok, message} = Chat.send_message(ctx.room.id, ctx.owner, %Send{body: "mine"})
      op = Ecto.UUID.generate()

      assert {:error, :invalid_operation_id} =
               Attachments.attach(message.id, ctx.owner, [allocation.id], "bad")

      assert {:error, :message_not_found} =
               Attachments.attach("bad", ctx.owner, [allocation.id], op)

      assert {:error, :invalid_upload_ids} =
               Attachments.attach(message.id, ctx.owner, ["bad"], op)

      assert {:error, :upload_invalid_state} =
               Attachments.attach(message.id, ctx.owner, [Ecto.UUID.generate()], op)

      conn =
        post(authed(ctx.owner), "/api/v1/messages/#{message.id}/attachments", %{
          "upload_session_ids" => [allocation.id],
          "operation_id" => "bad"
        })

      assert_object(json_response(conn, 400), "invalid_request", 400, %{
        "reason" => "invalid_operation_id"
      })
    end
  end

  describe "admin API" do
    test "a 10,001 character message body gives details.fields with too_long and the limit" do
      admin = fn -> put_req_header(build_conn(), "authorization", "Bearer test-admin-key") end

      %{"data" => room} =
        admin.()
        |> put("/admin/v1/rooms/by-key/catalog-#{System.unique_integer([:positive])}", %{
          "kind" => "group",
          "members" => [%{"subject" => "root", "role" => "admin"}]
        })
        |> json_response(201)

      body =
        admin.()
        |> post("/admin/v1/rooms/#{room["id"]}/messages", %{
          "type" => "system",
          "body" => String.duplicate("x", 10_001),
          "client_message_id" => Ecto.UUID.generate()
        })
        |> json_response(422)

      assert %{"code" => "validation_failed", "status" => 422} = body["error"]
      assert [%{"field" => "body", "code" => "too_long", "limit" => 10_000} = f] = fields(body)
      assert is_binary(f["message"])
    end
  end

  describe "Presence conflicts" do
    test "a stale intent version returns the current intent and version" do
      user = Ecto.UUID.generate()
      assert {:ok, %{version: 1}} = Narada.Presence.upsert_intent(user, "dnd", 0)

      assert {:error, {:version_conflict, "dnd", 1} = reason} =
               Narada.Presence.upsert_intent(user, "idle", 0)

      assert {:version_conflict, %{intent: "dnd", intent_version: 1}} =
               ErrorCodes.from_reason(reason)
    end
  end

  defp authed(user_id) do
    put_req_header(build_conn(), "authorization", "Bearer #{TestToken.sign(user_id)}")
  end

  defp fields(body), do: body["error"]["details"]["fields"]

  defp assert_object(body, code, status, details) do
    assert %{"error" => error} = body
    assert Map.keys(error) |> Enum.sort() == ~w(code details message status)
    assert error["code"] == code
    assert error["status"] == status
    assert error["message"] == ErrorCodes.message(String.to_existing_atom(code))
    assert error["details"] == details
  end
end
