defmodule NaradaWeb.PagingSyncTest do
  use NaradaWeb.ConnCase, async: true
  import Ecto.Query
  alias Narada.Chat.MessageParams
  alias Narada.Chat.MessageParams.Send

  alias Narada.{Chat, Ledger, Repo}
  alias Narada.Chat.Room
  alias Narada.TestToken
  alias NaradaWeb.RoomJSON

  setup %{conn: conn} do
    user_id = Ecto.UUID.generate()
    peer_id = Ecto.UUID.generate()
    room = direct_room_fixture(user_id, peer_id)
    %{conn: authorize(conn, user_id), user_id: user_id, peer_id: peer_id, room: room}
  end

  defp authorize(conn, user_id),
    do: conn |> recycle() |> put_req_header("authorization", "Bearer #{TestToken.sign(user_id)}")

  defp error(conn, path, status) do
    conn |> get(path) |> json_response(status) |> Map.fetch!("error")
  end

  describe "limit" do
    test "a non-integer limit is invalid_limit on history, events, search and sync", ctx do
      paths = [
        "/api/v1/rooms/#{ctx.room.id}/history?limit=",
        "/api/v1/rooms/#{ctx.room.id}/events?after_sequence=0&limit=",
        "/api/v1/rooms/#{ctx.room.id}/search?q=hi&limit=",
        "/api/v1/sync?limit="
      ]

      for path <- paths, bad <- ["abc", "1.5", "", "10x", "%20"] do
        assert %{"code" => "invalid_request", "details" => %{"reason" => "invalid_limit"}} =
                 error(ctx.conn, path <> bad, 400)
      end
    end

    test "an integer limit is clamped to its range", ctx do
      for body <- ~w(a b c), do: Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: body})

      zero = ctx.conn |> get("/api/v1/rooms/#{ctx.room.id}/history?limit=0") |> json_response(200)
      assert length(zero["data"]) == 1

      big =
        ctx.conn |> get("/api/v1/rooms/#{ctx.room.id}/history?limit=1000") |> json_response(200)

      assert length(big["data"]) == 3

      sync = ctx.conn |> get("/api/v1/sync?limit=-5") |> json_response(200)
      assert sync["has_more"] == false
    end
  end

  describe "history" do
    setup ctx do
      for body <- ~w(one two three four),
          do: Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: body})

      :ok
    end

    test "pages per mode", ctx do
      base = "/api/v1/rooms/#{ctx.room.id}/history"

      body = ctx.conn |> get(base <> "?limit=2") |> json_response(200)
      assert_schema(body, "HistoryPage")
      assert body["has_more"]
      assert body["next_before_sequence"] == 3
      assert body["next_after_sequence"] == nil

      last = ctx.conn |> get(base <> "?before_sequence=3&limit=5") |> json_response(200)
      assert_schema(last, "HistoryPage")
      refute last["has_more"]
      assert last["next_before_sequence"] == nil
      assert last["next_after_sequence"] == nil

      forward = ctx.conn |> get(base <> "?after_sequence=2&limit=5") |> json_response(200)
      assert_schema(forward, "HistoryPage")
      refute forward["has_more"]
      assert forward["next_before_sequence"] == nil
      assert forward["next_after_sequence"] == 4

      around = ctx.conn |> get(base <> "?around_sequence=3&limit=2") |> json_response(200)
      assert_schema(around, "HistoryPage")
      refute around["has_more"]
      assert around["next_before_sequence"] == nil
      assert around["next_after_sequence"] == nil
    end

    test "cursors, aliases and generation are strictly parsed", ctx do
      base = "/api/v1/rooms/#{ctx.room.id}/history"

      for query <- [
            "?before_sequence=x",
            "?after_sequence=-1",
            "?around_sequence=1.0",
            "?before_sequence=2&after_sequence=1",
            "?before=2",
            "?after=1",
            "?around=1"
          ] do
        assert %{"details" => %{"reason" => "invalid_cursor"}} =
                 error(ctx.conn, base <> query, 400)
      end

      assert %{"details" => %{"reason" => "invalid_generation"}} =
               error(ctx.conn, base <> "?generation=one", 400)

      assert %{"code" => "room_not_found"} = error(ctx.conn, base <> "?generation=9", 404)
    end

    test "events replay requires a non-negative integer cursor", ctx do
      base = "/api/v1/rooms/#{ctx.room.id}/events"

      for query <- ["", "?after_sequence=x", "?after_sequence=-1"] do
        assert %{"details" => %{"reason" => "invalid_cursor"}} =
                 error(ctx.conn, base <> query, 400)
      end

      page = ctx.conn |> get(base <> "?after_sequence=0&limit=2") |> json_response(200)
      assert_schema(page, "EventsPage")
      assert page["has_more"]
      assert page["next_after_sequence"] == 2
    end
  end

  describe "sync" do
    test "the body is exactly data, full_resync, next_cursor and has_more", ctx do
      body = ctx.conn |> get("/api/v1/sync") |> json_response(200)

      assert Enum.sort(Map.keys(body)) == ~w(data full_resync has_more next_cursor)
      assert Enum.sort(Map.keys(body["data"])) == ~w(message_hides removals rooms)
      assert body["full_resync"]
      refute body["has_more"]
      assert is_binary(body["next_cursor"])
      assert_schema(body, "SyncPage")

      # A client that pages a full resync until has_more is false sees every room (one page).
      seen = collect_rooms(ctx.conn, nil, [])
      assert Enum.map(seen, & &1["id"]) == [ctx.room.id]
    end

    test "a cursor page moves the cursor and returns the changed room", ctx do
      first = ctx.conn |> get("/api/v1/sync") |> json_response(200)
      {:ok, _} = Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: "hello"})

      page =
        ctx.conn
        |> get("/api/v1/sync", %{"cursor" => first["next_cursor"]})
        |> json_response(200)

      assert_schema(page, "SyncPage")
      refute page["full_resync"]
      assert page["next_cursor"] != first["next_cursor"]
      assert Enum.map(page["data"]["rooms"], & &1["id"]) == [ctx.room.id]
      assert page["data"]["removals"] == []
    end

    test "leaving is a removal with reason left", ctx do
      group = group_room_fixture(ctx.peer_id, [ctx.user_id])
      first = ctx.conn |> get("/api/v1/sync") |> json_response(200)
      assert group.id in Enum.map(first["data"]["rooms"], & &1["id"])

      assert {:ok, _} = Chat.remove_member(group.id, ctx.user_id, ctx.user_id)

      page =
        ctx.conn
        |> get("/api/v1/sync", %{"cursor" => first["next_cursor"]})
        |> assert_schema_page()

      assert [%{"id" => id, "reason" => "left", "version" => version}] = page["data"]["removals"]
      assert id == group.id
      assert is_integer(version) and version > 0
      refute group.id in Enum.map(page["data"]["rooms"], & &1["id"])
    end

    test "hiding is a removal with reason hidden, and a hidden room is not in a snapshot",
         ctx do
      first = ctx.conn |> get("/api/v1/sync") |> json_response(200)
      assert {:ok, _} = Chat.hide_room(ctx.room.id, ctx.user_id)

      page =
        ctx.conn
        |> get("/api/v1/sync", %{"cursor" => first["next_cursor"]})
        |> assert_schema_page()

      assert [%{"id" => id, "reason" => "hidden", "version" => version}] =
               page["data"]["removals"]

      assert id == ctx.room.id
      assert is_integer(version)
      assert page["data"]["rooms"] == []

      snapshot = ctx.conn |> get("/api/v1/sync") |> json_response(200)
      assert snapshot["data"] == %{"rooms" => [], "removals" => [], "message_hides" => []}
    end

    test "a changed room whose membership is hidden is reported as a removal", ctx do
      {:ok, message} = Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: "hello"})
      {:ok, _} = Chat.hide_room(ctx.room.id, ctx.user_id)
      first = ctx.conn |> get("/api/v1/sync") |> json_response(200)

      # A reaction changes the room for every member without un-hiding it.
      {:ok, _} =
        Chat.set_reaction(ctx.peer_id, ctx.room.id, %MessageParams.Reaction{
          operation_id: Ecto.UUID.generate(),
          message_id: message.id,
          emoji: "👍",
          present: true
        })

      page =
        ctx.conn
        |> get("/api/v1/sync", %{"cursor" => first["next_cursor"]})
        |> assert_schema_page()

      assert [%{"id" => id, "reason" => "hidden", "version" => version}] =
               page["data"]["removals"]

      assert id == ctx.room.id
      assert is_integer(version)
      assert page["data"]["rooms"] == []
    end

    test "a hide reaches a second device once, in order, across pages and repeated hides",
         ctx do
      {:ok, one} = Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: "one"})
      {:ok, two} = Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: "two"})
      first = ctx.conn |> get("/api/v1/sync") |> assert_schema_page()
      assert first["data"]["message_hides"] == []

      hide = fn message ->
        ctx.conn
        |> post("/api/v1/rooms/#{ctx.room.id}/messages/#{message.id}/hide")
        |> response(204)
      end

      hide.(two)
      hide.(one)
      hide.(two)
      hide.(one)

      page =
        ctx.conn
        |> get("/api/v1/sync", %{"cursor" => first["next_cursor"], "limit" => "1"})
        |> assert_schema_page()

      assert page["data"]["message_hides"] == [
               %{"room_id" => ctx.room.id, "message_id" => two.id}
             ]

      assert [%{"id" => room_id}] = page["data"]["rooms"]
      assert room_id == ctx.room.id
      assert page["has_more"]

      page2 =
        ctx.conn
        |> get("/api/v1/sync", %{"cursor" => page["next_cursor"], "limit" => "1"})
        |> assert_schema_page()

      assert page2["data"]["message_hides"] == [
               %{"room_id" => ctx.room.id, "message_id" => one.id}
             ]

      refute page2["has_more"]

      done =
        ctx.conn |> get("/api/v1/sync", %{"cursor" => page2["next_cursor"]}) |> json_response(200)

      assert done["data"]["message_hides"] == []
    end

    test "other members' syncs do not include the hide", ctx do
      {:ok, message} = Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: "mine"})
      peer_conn = authorize(ctx.conn, ctx.peer_id)
      first = peer_conn |> get("/api/v1/sync") |> assert_schema_page()

      ctx.conn
      |> post("/api/v1/rooms/#{ctx.room.id}/messages/#{message.id}/hide")
      |> response(204)

      page =
        peer_conn
        |> get("/api/v1/sync", %{"cursor" => first["next_cursor"]})
        |> assert_schema_page()

      assert page["data"]["message_hides"] == []
      assert page["data"]["rooms"] == []
    end

    defp assert_schema_page(conn) do
      body = json_response(conn, 200)
      assert_schema(body, "SyncPage")
      body
    end

    defp collect_rooms(conn, cursor, acc) do
      params = if cursor, do: %{"cursor" => cursor}, else: %{}
      page = conn |> get("/api/v1/sync", params) |> json_response(200)
      acc = acc ++ page["data"]["rooms"]
      if page["has_more"], do: collect_rooms(conn, page["next_cursor"], acc), else: acc
    end
  end

  describe "room" do
    test "high_water_sequence is the ledger high water, last_message_sequence is not", ctx do
      {:ok, message} = Chat.send_message(ctx.room.id, ctx.peer_id, %Send{body: "react to me"})

      before_reaction =
        ctx.conn |> get("/api/v1/rooms/#{ctx.room.id}") |> assert_response(200, "Room")

      assert before_reaction["high_water_sequence"] == message.sequence
      assert before_reaction["last_message_sequence"] == message.sequence

      assert {:ok, _} =
               Chat.set_reaction(ctx.user_id, ctx.room.id, %MessageParams.Reaction{
                 operation_id: Ecto.UUID.generate(),
                 message_id: message.id,
                 emoji: "👍",
                 present: true
               })

      after_reaction =
        ctx.conn |> get("/api/v1/rooms/#{ctx.room.id}") |> assert_response(200, "Room")

      {:ok, metadata} = Ledger.join_metadata(ctx.room.id, ctx.user_id)

      assert after_reaction["high_water_sequence"] ==
               RoomJSON.join_reply(metadata).high_water_sequence

      assert after_reaction["high_water_sequence"] ==
               Repo.get!(Room, ctx.room.id).high_water_sequence

      assert after_reaction["high_water_sequence"] > message.sequence
      assert after_reaction["last_message_sequence"] == message.sequence
    end

    test "the inbox is a Page response with has_more false", ctx do
      body = ctx.conn |> get("/api/v1/inbox") |> json_response(200)
      assert_schema(body, "InboxPage")
      assert body["has_more"] == false
      assert body["next_cursor"] == nil
    end
  end

  describe "device checkpoints" do
    setup ctx do
      installation_id = Ecto.UUID.generate()

      ctx.conn
      |> put("/api/v1/devices/current", %{
        "installation_id" => installation_id,
        "platform" => "ios"
      })
      |> json_response(200)

      %{installation_id: installation_id}
    end

    defp checkpoint(ctx, body) do
      ctx.conn
      |> authorize(ctx.user_id)
      |> patch("/api/v1/devices/current/checkpoints", body)
    end

    test "takes the array form and keeps the highest sequence", ctx do
      body = %{
        "installation_id" => ctx.installation_id,
        "delivered_room_sequences" => [%{"room_id" => ctx.room.id, "sequence" => 5}]
      }

      device = ctx |> checkpoint(body) |> assert_response(200, "Device")
      assert device["delivered_room_sequences"] == [%{"room_id" => ctx.room.id, "sequence" => 5}]

      lower = put_in(body, ["delivered_room_sequences", Access.at(0), "sequence"], 4)

      assert %{"code" => "invalid_request", "details" => %{"reason" => "invalid_checkpoint"}} =
               ctx |> checkpoint(lower) |> json_response(400) |> Map.fetch!("error")

      same =
        ctx
        |> checkpoint(%{"installation_id" => ctx.installation_id})
        |> assert_response(200, "Device")

      assert same["delivered_room_sequences"] == device["delivered_room_sequences"]
    end

    test "refuses the old map form and malformed entries", ctx do
      for entries <- [
            %{ctx.room.id => 1},
            [%{"room_id" => "not-a-uuid", "sequence" => 1}],
            [%{"room_id" => ctx.room.id, "sequence" => "1"}],
            [%{"room_id" => ctx.room.id, "sequence" => -1}],
            [%{"room_id" => ctx.room.id}],
            ["x"],
            nil
          ] do
        body = %{"installation_id" => ctx.installation_id, "delivered_room_sequences" => entries}

        assert %{"details" => %{"reason" => "invalid_checkpoint"}} =
                 ctx |> checkpoint(body) |> json_response(400) |> Map.fetch!("error")
      end
    end

    test "installation_id is a string of 1 to 128 characters", ctx do
      for bad <- [nil, 5, "", String.duplicate("a", 129)] do
        body = if is_nil(bad), do: %{}, else: %{"installation_id" => bad}

        assert %{"details" => %{"reason" => "invalid_installation_id"}} =
                 ctx |> checkpoint(body) |> json_response(400) |> Map.fetch!("error")
      end

      assert %{"code" => "device_not_found"} =
               ctx
               |> checkpoint(%{"installation_id" => "unknown"})
               |> json_response(404)
               |> Map.fetch!("error")
    end
  end

  describe "paged first sync" do
    defp sync(conn, params), do: conn |> get("/api/v1/sync", params) |> json_response(200)

    defp snapshot_pages(conn, limit) do
      Stream.unfold({:start, nil}, fn
        :done ->
          nil

        {:start, _} ->
          page = sync(conn, %{"limit" => limit})
          {page, if(page["has_more"], do: page["next_cursor"], else: :done)}

        cursor ->
          page = sync(conn, %{"limit" => limit, "cursor" => cursor})
          {page, if(page["has_more"], do: page["next_cursor"], else: :done)}
      end)
      |> Enum.to_list()
    end

    defp rooms_for(user_id, count) do
      for _ <- 1..count, do: direct_room_fixture(user_id, Ecto.UUID.generate())
    end

    defp snapshot_token(payload, opts \\ []),
      do: Phoenix.Token.sign(NaradaWeb.Endpoint, "user sync snapshot v1", payload, opts)

    test "250 rooms at limit 100 come as 100, 100 and 50 without a gap or a repeat", ctx do
      user_id = Ecto.UUID.generate()
      rooms = rooms_for(user_id, 250)
      conn = authorize(ctx.conn, user_id)

      pages = snapshot_pages(conn, 100)

      assert Enum.map(pages, &length(&1["data"]["rooms"])) == [100, 100, 50]
      assert Enum.map(pages, & &1["has_more"]) == [true, true, false]

      for page <- pages do
        assert page["full_resync"] == true
        assert page["data"]["removals"] == []
        assert page["data"]["message_hides"] == []
      end

      ids = Enum.flat_map(pages, fn page -> Enum.map(page["data"]["rooms"], & &1["id"]) end)
      assert ids == Enum.sort(ids)
      assert Enum.sort(ids) == rooms |> Enum.map(& &1.id) |> Enum.sort()
    end

    test "a user with no rooms gets one empty page", ctx do
      conn = authorize(ctx.conn, Ecto.UUID.generate())
      assert [page] = snapshot_pages(conn, 100)
      assert page["data"]["rooms"] == []
      assert page["has_more"] == false and page["full_resync"] == true
    end

    test "exactly 100 rooms at limit 100 is one page", ctx do
      user_id = Ecto.UUID.generate()
      rooms_for(user_id, 100)
      conn = authorize(ctx.conn, user_id)

      assert [page] = snapshot_pages(conn, 100)
      assert length(page["data"]["rooms"]) == 100
      assert page["has_more"] == false
    end

    test "a room changed mid-snapshot is reported by the following incremental call", ctx do
      user_id = Ecto.UUID.generate()
      rooms = rooms_for(user_id, 3)
      conn = authorize(ctx.conn, user_id)

      first = sync(conn, %{"limit" => 2})
      assert first["has_more"] == true

      changed = hd(rooms)
      {:ok, _} = Chat.send_message(changed.id, user_id, %Send{body: "during"})

      last = sync(conn, %{"limit" => 2, "cursor" => first["next_cursor"]})
      assert last["has_more"] == false

      incremental = sync(conn, %{"cursor" => last["next_cursor"]})
      assert incremental["full_resync"] == false
      assert changed.id in Enum.map(incremental["data"]["rooms"], & &1["id"])
    end

    test "tampered, foreign, expired and above-high-water snapshot cursors are 409", ctx do
      user_id = Ecto.UUID.generate()
      rooms_for(user_id, 2)
      conn = authorize(ctx.conn, user_id)
      room_id = Ecto.UUID.generate()

      cursors = [
        tampered: snapshot_token({user_id, 0, room_id}) <> "x",
        foreign: snapshot_token({Ecto.UUID.generate(), 0, room_id}),
        expired:
          snapshot_token({user_id, 0, room_id}, signed_at: System.system_time(:second) - 3601),
        above_high_water: snapshot_token({user_id, 10_000, room_id})
      ]

      for {name, cursor} <- cursors do
        assert %{"code" => "sync_cursor_expired", "status" => 409} =
                 conn
                 |> get("/api/v1/sync", %{"cursor" => cursor})
                 |> json_response(409)
                 |> Map.fetch!("error"),
               "#{name}"
      end
    end

    test "a snapshot cursor whose high water was pruned is 409", ctx do
      user_id = Ecto.UUID.generate()
      rooms_for(user_id, 2)
      conn = authorize(ctx.conn, user_id)

      first = sync(conn, %{"limit" => 1})
      assert first["has_more"] == true

      Repo.update_all(
        from(state in Narada.Sync.UserSyncState, where: state.user_id == ^user_id),
        set: [floor_sequence: 1_000, high_water_sequence: 2_000]
      )

      assert %{"code" => "sync_cursor_expired"} =
               conn
               |> get("/api/v1/sync", %{"cursor" => first["next_cursor"]})
               |> json_response(409)
               |> Map.fetch!("error")
    end
  end
end
