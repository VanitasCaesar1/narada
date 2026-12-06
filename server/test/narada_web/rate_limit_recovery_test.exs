defmodule NaradaWeb.RateLimitRecoveryTest do
  @moduledoc """
  A client recovering from being offline must never meet `rate_limited` with the default
  limits. Each test replays the worst case the SDK produces and counts the requests it needs
  against the class's default.
  """
  use NaradaWeb.ChannelCase, async: false
  import Plug.Conn, only: [put_req_header: 3]
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, get: 3, recycle: 1, json_response: 2]

  alias Narada.Chat
  alias Narada.Chat.MessageParams.Send
  alias Narada.{Limits, TestToken}
  alias NaradaWeb.UserSocket

  @moduletag timeout: 300_000

  defp authed(conn, user_id),
    do: conn |> recycle() |> put_req_header("authorization", "Bearer #{TestToken.sign(user_id)}")

  defp assert_not_limited(conn) do
    refute conn.status == 429, "rate_limited: #{conn.resp_body}"
    conn
  end

  test "a cold-start sync of 1,000 rooms paged at limit 200 needs 5 sync requests" do
    conn = build_conn()
    user_id = Ecto.UUID.generate()
    for _ <- 1..1_000, do: direct_room_fixture(user_id, Ecto.UUID.generate())

    {room_count, requests} = sync_all(authed(conn, user_id), nil, 0, 0)

    assert room_count == 1_000
    assert requests == 5
    assert requests <= Limits.rate_limit(:sync)
  end

  defp sync_all(conn, cursor, rooms, requests) do
    params = if cursor, do: %{"cursor" => cursor, "limit" => 200}, else: %{"limit" => 200}
    body = conn |> get("/api/v1/sync", params) |> assert_not_limited() |> json_response(200)
    rooms = rooms + length(body["data"]["rooms"])

    if body["has_more"],
      do: sync_all(conn, body["next_cursor"], rooms, requests + 1),
      else: {rooms, requests + 1}
  end

  test "a 1,000-event catch-up paged at the history maximum needs 10 read requests" do
    conn = build_conn()
    user_id = Ecto.UUID.generate()
    peer_id = Ecto.UUID.generate()
    room = direct_room_fixture(user_id, peer_id)
    base = room_high_water(conn, user_id, room)

    for n <- 1..1_000,
        do: {:ok, _} = Chat.send_message(room.id, peer_id, %Send{body: "m#{n}"})

    page = Limits.history_limit_max()
    {events, requests} = replay_all(authed(conn, user_id), room.id, base, page, 0, 0)

    assert events == 1_000
    assert requests == 10
    assert requests <= Limits.rate_limit(:read)
  end

  defp room_high_water(conn, user_id, room) do
    body =
      conn
      |> authed(user_id)
      |> get("/api/v1/rooms/#{room.id}/events?after_sequence=0&limit=1")
      |> json_response(200)

    body["high_water_sequence"]
  end

  defp replay_all(conn, room_id, after_sequence, limit, events, requests) do
    path = "/api/v1/rooms/#{room_id}/events?after_sequence=#{after_sequence}&limit=#{limit}"
    body = conn |> get(path) |> assert_not_limited() |> json_response(200)
    events = events + length(body["data"])

    if body["has_more"],
      do: replay_all(conn, room_id, body["next_after_sequence"], limit, events, requests + 1),
      else: {events, requests + 1}
  end

  test "delivered and read receipts for 100 messages in a 20-member room stay under receipt" do
    sender = Ecto.UUID.generate()
    receivers = for _ <- 1..19, do: Ecto.UUID.generate()
    room = group_room_fixture(sender, receivers)

    ids =
      for n <- 1..100 do
        {:ok, message} = Chat.send_message(room.id, sender, %Send{body: "m#{n}"})
        message.id
      end

    # The SDK sends one read receipt per message at worst and coalesces delivered receipts to at
    # most one per room per second, so a minute holds at most 60 of them.
    delivered_per_minute = 60
    per_member = length(ids) + delivered_per_minute

    for user_id <- receivers do
      {:ok, socket} = connect(UserSocket, %{}, socket_params(user_id))
      {:ok, _, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})

      for n <- 1..delivered_per_minute do
        ref = push(socket, "receipt:delivered", %{"message_id" => Enum.at(ids, n - 1)})
        assert_reply ref, :ok, %{}
      end

      for id <- ids do
        ref = push(socket, "receipt:read", %{"message_id" => id})
        assert_reply ref, :ok, _
      end

      # Nothing was limited, and what is left of the minute's allowance is positive.
      assert Narada.RateLimit.check(user_id, :receipt) == :ok
    end

    assert per_member == 160
    assert per_member < Limits.rate_limit(:receipt)
  end
end
