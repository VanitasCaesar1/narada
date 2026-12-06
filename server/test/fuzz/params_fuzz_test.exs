defmodule Narada.ParamsFuzzTest do
  @moduledoc """
  Generated input for every parser of untrusted input. A parser returns `{:ok, _}` or
  `{:error, reason}` with a catalogued reason, and never raises.

  Private parsers are reached through their nearest public function, with the full request
  path where a controller owns the parser:

    * `RoomController.preferences/1`: `PATCH /api/v1/rooms/:room_id/me`
    * `Attachments.validate_files/1`: `POST /api/v1/rooms/:room_id/uploads`
    * `Chat.parse_upsert/2`: `Chat.upsert_room_by_key/2`
    * `Admin.TokenController.validate/1`: `POST /admin/v1/tokens`
    * `Admin.MessageController.validate/1`: `POST /admin/v1/rooms/:room_id/messages`
    * the `:subject` of the admin user and member routes

  Over HTTP the property is the status and the error object: 2xx, or a catalogued code that is
  not `internal`. `ConnTest` re-raises anything the endpoint raises, so a crash fails the test.

  Not async: the token tests change application config.
  """
  use NaradaWeb.ConnCase, async: false
  use ExUnitProperties

  alias Narada.{Attachments, Chat, Fuzz, Sync, TestToken}
  alias NaradaWeb.{MessageParams, Params}

  @moduletag :fuzz
  # `FUZZ_RUNS=10000` takes minutes; the CI job has its own limit.
  @moduletag timeout: :infinity
  @moduletag :capture_log

  @reasons ~w(invalid_payload invalid_cursor invalid_limit invalid_generation invalid_silent
              invalid_reply invalid_upload_ids too_many_attachments invalid_operation_id
              invalid_expected_revision invalid_reaction invalid_preferences)a

  # What a JSON body can hold: valid UTF-8 only, see `Fuzz.text/1`.
  defp wire_params(fields), do: Fuzz.params(fields, valid: true)

  # The result of a parser: a success shape, or an error whose reason is catalogued.
  defp assert_parsed(result, scope \\ :client) do
    case result do
      {:ok, _value} ->
        :ok

      {:error, reason} ->
        assert Fuzz.catalogued?(reason, scope), "uncatalogued: #{inspect(reason)}"
    end
  end

  # An HTTP response: success, or an error object with a catalogued code that is not `internal`.
  defp assert_response(conn) do
    if conn.status in 200..299 do
      :ok
    else
      assert %{"error" => %{"code" => code}} = Jason.decode!(conn.resp_body)
      assert code in Fuzz.codes()
      refute code == "internal", "internal error, status #{conn.status}"
    end
  end

  describe "NaradaWeb.Params" do
    property "fetch/4 returns a value or the caller's reason" do
      type =
        one_of([
          member_of([:uuid, :boolean, :integer, :pos_integer, :non_neg_integer, :string, :map]),
          map(member_of([1, 10, 64]), &{:uuid_list, &1}),
          map(member_of([1, 10, 64]), &{:distinct_uuids, &1}),
          map(list_of(Fuzz.text(), max_length: 4), &{:enum, &1})
        ])

      check all(
              type <- type,
              reason <- member_of(@reasons),
              source <- member_of([:body, :query]),
              value <-
                one_of([Fuzz.any_value(), Fuzz.text(), list_of(Fuzz.uuid(), max_length: 70)]),
              required <- boolean(),
              min <- member_of([0, 1, 5]),
              max <- member_of([:infinity, 0, 5, 200]),
              present <- boolean(),
              params = if(present, do: %{"k" => value}, else: %{}),
              opts = [reason: reason, source: source, required: required, min: min, max: max],
              max_runs: Fuzz.runs()
            ) do
        result = Params.fetch(params, "k", type, opts)
        assert_parsed(result)
        with {:error, error} <- result, do: assert(error == reason)
      end
    end

    property "limit/3 clamps an integer and refuses everything else" do
      check all(
              value <- one_of([Fuzz.any_value(), Fuzz.text(), map(Fuzz.number(), &to_string/1)]),
              present <- boolean(),
              query = if(present, do: %{"limit" => value}, else: %{}),
              max_runs: Fuzz.runs()
            ) do
        case Params.limit(query, 20, 100) do
          {:ok, limit} -> assert limit in 1..100
          {:error, reason} -> assert reason == :invalid_limit and Fuzz.catalogued?(reason)
        end
      end
    end

    property "uuid?/1 answers for any term" do
      check all(value <- one_of([Fuzz.any_value(), Fuzz.text()]), max_runs: Fuzz.runs()) do
        assert is_boolean(Params.uuid?(value))
      end
    end
  end

  describe "NaradaWeb.MessageParams" do
    defp send_fields do
      [
        {"client_message_id", Fuzz.valid_uuid()},
        {"body", Fuzz.text()},
        {"type", member_of(["text", "custom", "system"])},
        {"custom", map_of(Fuzz.text(), Fuzz.json_value(), max_length: 3)},
        {"silent", boolean()},
        {"reply_to_id", Fuzz.valid_uuid()},
        {"attachments", list_of(Fuzz.valid_uuid(), max_length: 12)}
      ]
    end

    defp op_fields do
      [
        {"operation_id", Fuzz.valid_uuid()},
        {"expected_revision", integer(1..50)},
        {"body", Fuzz.text()},
        {"emoji", string(:printable, min_length: 1, max_length: 8)},
        {"present", boolean()}
      ]
    end

    property "send/1" do
      check all(params <- Fuzz.params_or_garbage(send_fields()), max_runs: Fuzz.runs()) do
        assert_parsed(MessageParams.send(params))
      end
    end

    property "edit/2, delete/2 and reaction/2" do
      check all(
              params <- Fuzz.params_or_garbage(op_fields()),
              message_id <- Fuzz.any_value(),
              max_runs: Fuzz.runs()
            ) do
        assert_parsed(MessageParams.edit(params, message_id))
        assert_parsed(MessageParams.delete(params, message_id))
        assert_parsed(MessageParams.reaction(params, message_id))
      end
    end
  end

  describe "Narada.Sync.decode_any_cursor/2" do
    @salts ["user sync v1", "user sync snapshot v1", "other"]

    property "classifies a cursor or reports an expired one" do
      user_id = Ecto.UUID.generate()

      signed =
        gen all(
              salt <- member_of(@salts),
              term <-
                one_of([
                  Fuzz.any_value(),
                  map({integer(), integer(), Fuzz.text()}, fn {a, b, c} -> {user_id, a, b, c} end),
                  map({integer(-5..10_000), Fuzz.text()}, fn {n, id} -> {user_id, n, id} end),
                  map(integer(-5..10_000), &{user_id, &1})
                ])
            ) do
          Phoenix.Token.sign(NaradaWeb.Endpoint, salt, term)
        end

      check all(
              cursor <- one_of([Fuzz.text(), signed, map(signed, &String.slice(&1, 0..-3//1))]),
              max_runs: Fuzz.runs()
            ) do
        case Sync.decode_any_cursor(cursor, user_id) do
          {:snapshot, high_water, room_id} ->
            assert high_water >= 0 and is_binary(room_id)

          {:incremental, sequence} ->
            assert sequence >= 0

          {:error, reason} ->
            assert reason == :sync_cursor_expired and Fuzz.catalogued?(reason)
        end
      end
    end
  end

  describe "Chat.parse_upsert/2, through Chat.upsert_room_by_key/2" do
    defp upsert_fields do
      [
        {"kind", member_of(["direct", "group"])},
        {"name", Fuzz.text(valid: true)},
        {"frozen", boolean()},
        {"send_until", member_of(["2031-01-01T00:00:00Z", "2020-01-01T00:00:00.5Z"])},
        {"members",
         list_of(
           wire_params([
             {"subject", string(:alphanumeric, min_length: 1, max_length: 12)},
             {"role", member_of(["admin", "member"])},
             {"display_name", Fuzz.text(valid: true)},
             {"avatar_url", member_of(["https://example.com/a.png", "ftp://x"])},
             {"send_blocked", boolean()}
           ]),
           max_length: 4
         )}
      ]
    end

    property "returns the room or a catalogued error" do
      check all(
              key <-
                one_of([
                  Fuzz.text(valid: true),
                  string(:alphanumeric, min_length: 1, max_length: 20)
                ]),
              params <- wire_params(upsert_fields()),
              max_runs: Fuzz.runs()
            ) do
        case Chat.upsert_room_by_key(key, params) do
          {:ok, _room, status} -> assert status in [:created, :updated]
          {:error, _} = error -> assert_parsed(error, :admin)
        end
      end
    end
  end

  describe "Attachments.validate_files/1, through the uploads route" do
    defp file_fields do
      [
        {"filename", Fuzz.text(valid: true)},
        {"content_type", member_of(["application/pdf", "image/png", "text/plain"])},
        {"size_bytes", integer(-5..2_000)},
        {"checksum_sha256", map(binary(length: 32), &Base.encode16(&1, case: :lower))},
        {"checksum_md5", map(binary(length: 16), &Base.encode16(&1, case: :lower))}
      ]
    end

    property "accepts the files or answers with a catalogued error" do
      user_id = Ecto.UUID.generate()
      room = group_room_fixture(user_id, [Ecto.UUID.generate()])
      conn = put_req_header(build_conn(), "authorization", "Bearer #{TestToken.sign(user_id)}")

      files =
        frequency([
          {8,
           list_of(one_of([wire_params(file_fields()), Fuzz.any_value(valid: true)]),
             max_length: 12
           )},
          {2, Fuzz.any_value(valid: true)}
        ])

      check all(
              files <- files,
              room_id <- member_of([room.id, "x", Ecto.UUID.generate()]),
              max_runs: Fuzz.runs()
            ) do
        conn |> post("/api/v1/rooms/#{room_id}/uploads", %{"files" => files}) |> assert_response()
      end
    end

    property "Attachments.allocate/3 returns an error tuple for any files" do
      check all(
              files <-
                one_of([
                  Fuzz.any_value(valid: true),
                  list_of(Fuzz.any_value(valid: true), max_length: 12)
                ]),
              max_runs: Fuzz.runs()
            ) do
        case Attachments.allocate(Ecto.UUID.generate(), Ecto.UUID.generate(), files) do
          {:ok, _} -> :ok
          {:error, _} = error -> assert_parsed(error)
        end
      end
    end
  end

  describe "RoomController.preferences/1, through PATCH /rooms/:room_id/me" do
    property "applies the preferences or answers with a catalogued error" do
      user_id = Ecto.UUID.generate()
      room = group_room_fixture(user_id, [Ecto.UUID.generate()])
      conn = put_req_header(build_conn(), "authorization", "Bearer #{TestToken.sign(user_id)}")

      check all(
              body <-
                wire_params([{"notifications_muted", boolean()}, {"archived", boolean()}]),
              max_runs: Fuzz.runs()
            ) do
        conn |> patch("/api/v1/rooms/#{room.id}/me", body) |> assert_response()
      end
    end
  end

  describe "Admin.TokenController.validate/1, through POST /admin/v1/tokens" do
    setup %{conn: conn} do
      admin_env = Application.get_env(:narada, :admin)
      on_exit(fn -> Application.put_env(:narada, :admin, admin_env) end)
      Application.put_env(:narada, :admin, Keyword.put(admin_env, :token_mint, true))
      {:ok, conn: put_req_header(conn, "authorization", "Bearer test-admin-key")}
    end

    property "mints a token or answers with a catalogued error", %{conn: conn} do
      check all(
              body <-
                wire_params([
                  {"subject", string(:alphanumeric, min_length: 1, max_length: 20)},
                  {"ttl_seconds", integer(0..100_000)},
                  {"name", Fuzz.text(valid: true)},
                  {"picture", Fuzz.text(valid: true)}
                ]),
              max_runs: Fuzz.runs()
            ) do
        conn |> post("/admin/v1/tokens", body) |> assert_response()
      end
    end
  end

  describe "Admin.MessageController.validate/1, through POST /admin/v1/rooms/:room_id/messages" do
    property "sends the message or answers with a catalogued error", %{conn: conn} do
      room = group_room_fixture(Ecto.UUID.generate(), [Ecto.UUID.generate()])
      conn = put_req_header(conn, "authorization", "Bearer test-admin-key")

      check all(
              body <-
                wire_params([
                  {"client_message_id", Fuzz.valid_uuid()},
                  {"type", member_of(["system", "text", "custom"])},
                  {"body", Fuzz.text(valid: true)},
                  {"custom",
                   map_of(Fuzz.text(valid: true), Fuzz.json_value(valid: true), max_length: 3)},
                  {"silent", boolean()},
                  {"sender_subject", Fuzz.text(valid: true)}
                ]),
              max_runs: Fuzz.runs()
            ) do
        conn |> post("/admin/v1/rooms/#{room.id}/messages", body) |> assert_response()
      end
    end
  end

  describe "a subject in the path of the admin routes" do
    property "is accepted or answered with a catalogued error, NUL included", %{conn: conn} do
      room = group_room_fixture(Ecto.UUID.generate(), [Ecto.UUID.generate()])
      conn = put_req_header(conn, "authorization", "Bearer test-admin-key")

      check all(
              subject <- Fuzz.text(valid: true),
              max_runs: Fuzz.runs()
            ) do
        # The prefix keeps the segment non-empty so the route matches.
        encoded = URI.encode("s" <> subject, &URI.char_unreserved?/1)

        conn |> post("/admin/v1/users/#{encoded}/suspend") |> assert_response()
        conn |> post("/admin/v1/users/#{encoded}/unsuspend") |> assert_response()
        conn |> put("/admin/v1/rooms/#{room.id}/members/#{encoded}", %{}) |> assert_response()
        conn |> delete("/admin/v1/rooms/#{room.id}/members/#{encoded}") |> assert_response()
      end
    end
  end
end
