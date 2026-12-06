defmodule NaradaWeb.MessageRulesTransportTest do
  @moduledoc """
  One request, one answer on HTTP and on the socket: the same malformed send, edit, delete
  or reaction gets the same error object, the same bounds apply, and idempotent retries
  behave alike.
  """
  use NaradaWeb.ChannelCase, async: false

  import Phoenix.ConnTest, except: [connect: 3]
  import Ecto.Query, only: [from: 2]
  import Plug.Conn, only: [put_req_header: 3]

  alias Narada.Chat.MessageParams.Send
  alias Narada.Chat.{Message, RoomEvent}
  alias Narada.{Chat, Repo, TestToken}
  alias NaradaWeb.UserSocket

  setup do
    u1 = Ecto.UUID.generate()
    u2 = Ecto.UUID.generate()
    room = direct_room_fixture(u1, u2)
    {:ok, message} = Chat.send_message(room.id, u1, %Send{body: "target"})
    {:ok, socket} = connect(UserSocket, %{}, socket_params(u1))
    {:ok, _reply, socket} = subscribe_and_join(socket, "room:#{room.id}", %{})
    %{u1: u1, u2: u2, room: room, message: message, socket: socket}
  end

  defp api(user_id),
    do: put_req_header(build_conn(), "authorization", "Bearer #{TestToken.sign(user_id)}")

  defp base(room), do: "/api/v1/rooms/#{room.id}/messages"

  defp id, do: Ecto.UUID.generate()

  # The error object of the same request on each transport.
  defp http_error(ctx, :send, body, status),
    do: api(ctx.u1) |> post(base(ctx.room), body) |> json_response(status) |> Map.fetch!("error")

  defp http_error(ctx, :edit, body, status),
    do:
      api(ctx.u1)
      |> patch("#{base(ctx.room)}/#{ctx.message.id}", body)
      |> json_response(status)
      |> Map.fetch!("error")

  defp http_error(ctx, :delete, body, status),
    do:
      api(ctx.u1)
      |> delete("#{base(ctx.room)}/#{ctx.message.id}", body)
      |> json_response(status)
      |> Map.fetch!("error")

  defp http_error(ctx, :reaction, body, status),
    do:
      api(ctx.u1)
      |> put("#{base(ctx.room)}/#{ctx.message.id}/reaction", body)
      |> json_response(status)
      |> Map.fetch!("error")

  @events %{
    send: "message:send",
    edit: "message:edit",
    delete: "message:delete",
    reaction: "reaction:set"
  }

  defp channel_error(ctx, kind, body) do
    payload = if kind == :send, do: body, else: Map.put(body, "message_id", ctx.message.id)
    ref = push(ctx.socket, Map.fetch!(@events, kind), payload)
    assert_reply ref, :error, error, 5_000
    wire(error)
  end

  describe "the same malformed request" do
    test "gets the same error object on both transports", ctx do
      edit = %{"operation_id" => id(), "expected_revision" => 1, "body" => "x"}
      reaction = %{"operation_id" => id(), "emoji" => "👍", "present" => true}

      cases = [
        {:send, %{}, "invalid_operation_id"},
        {:send, %{"client_message_id" => "x"}, "invalid_operation_id"},
        {:send, %{"client_message_id" => id(), "body" => 1}, "invalid_payload"},
        {:send, %{"client_message_id" => id(), "custom" => []}, "invalid_payload"},
        {:send, %{"client_message_id" => id(), "silent" => "false"}, "invalid_silent"},
        {:send, %{"client_message_id" => id(), "reply_to_id" => "x"}, "invalid_reply"},
        {:send, %{"client_message_id" => id(), "reply_to_id" => id()}, "invalid_reply"},
        {:edit, Map.delete(edit, "operation_id"), "invalid_operation_id"},
        {:edit, Map.put(edit, "expected_revision", "3"), "invalid_expected_revision"},
        {:edit, Map.delete(edit, "body"), "invalid_payload"},
        {:delete, Map.delete(edit, "expected_revision"), "invalid_expected_revision"},
        {:delete, Map.put(edit, "operation_id", "x"), "invalid_operation_id"},
        {:reaction, Map.put(reaction, "emoji", ""), "invalid_reaction"},
        {:reaction, Map.put(reaction, "emoji", "word"), "invalid_reaction"},
        {:reaction, Map.put(reaction, "present", "true"), "invalid_payload"}
      ]

      for {kind, body, reason} <- cases do
        http = http_error(ctx, kind, body, 400)
        assert http["code"] == "invalid_request"
        assert http["details"] == %{"reason" => reason}
        assert channel_error(ctx, kind, body) == http, "#{kind} #{reason}"
      end
    end

    test "a channel edit without operation_id and an HTTP revision \"3\" are invalid_request",
         ctx do
      no_op = %{"expected_revision" => 1, "body" => "x"}
      assert %{"code" => "invalid_request", "status" => 400} = channel_error(ctx, :edit, no_op)

      assert %{"code" => "invalid_request", "status" => 400} =
               http_error(
                 ctx,
                 :edit,
                 %{"operation_id" => id(), "expected_revision" => "3", "body" => "x"},
                 400
               )
    end

    test "a send without client_message_id is invalid_operation_id on both", ctx do
      assert %{"details" => %{"reason" => "invalid_operation_id"}} =
               http_error(ctx, :send, %{"body" => "x"}, 400)

      assert %{"details" => %{"reason" => "invalid_operation_id"}} =
               channel_error(ctx, :send, %{"body" => "x"})
    end

    test "a client system type is reserved_type on both", ctx do
      body = %{"client_message_id" => id(), "type" => "system", "body" => "x"}
      http = http_error(ctx, :send, body, 422)
      assert http["code"] == "reserved_type"
      assert channel_error(ctx, :send, body) == http
    end
  end

  describe "silent sends over HTTP" do
    test "are accepted, add no unread and are editable by the sender", ctx do
      unread = Chat.get_member(ctx.room.id, ctx.u2).unread_count

      data =
        api(ctx.u1)
        |> post(base(ctx.room), %{"client_message_id" => id(), "body" => "q", "silent" => true})
        |> json_response(201)
        |> Map.fetch!("data")

      assert data["silent"] == true
      assert Chat.get_member(ctx.room.id, ctx.u2).unread_count == unread

      edited =
        api(ctx.u1)
        |> patch("#{base(ctx.room)}/#{data["id"]}", %{
          "operation_id" => id(),
          "expected_revision" => data["revision"],
          "body" => "q2"
        })
        |> json_response(200)

      assert edited["data"]["body"] == "q2"
    end
  end

  describe "idempotency over HTTP" do
    test "a resend is 201 with the same id and no second room.event", ctx do
      body = %{"client_message_id" => id(), "body" => "x"}

      room_id = ctx.room.id
      count = fn -> Repo.aggregate(from(e in RoomEvent, where: e.room_id == ^room_id), :count) end

      first = api(ctx.u1) |> post(base(ctx.room), body) |> json_response(201)
      events = count.()
      assert_receive %Phoenix.Socket.Message{event: "room.event"}, 1_000

      again = api(ctx.u1) |> post(base(ctx.room), body) |> json_response(201)
      assert again["data"]["id"] == first["data"]["id"]
      assert count.() == events
      refute_receive %Phoenix.Socket.Message{event: "room.event"}, 200
    end

    test "written-out defaults replay and a changed body conflicts", ctx do
      cmid = id()
      first = api(ctx.u1) |> post(base(ctx.room), %{"client_message_id" => cmid, "body" => "x"})
      assert %{"data" => %{"id" => message_id}} = json_response(first, 201)

      replay =
        api(ctx.u1)
        |> post(base(ctx.room), %{"client_message_id" => cmid, "body" => "x", "silent" => false})

      assert %{"data" => %{"id" => ^message_id}} = json_response(replay, 201)

      other = api(ctx.u1) |> post(base(ctx.room), %{"client_message_id" => cmid, "body" => "y"})

      assert %{"error" => %{"code" => "operation_conflict", "status" => 422}} =
               json_response(other, 422)

      unknown_key =
        api(ctx.u1)
        |> post(base(ctx.room), %{"client_message_id" => cmid, "body" => "x", "future" => 1})

      assert %{"data" => %{"id" => ^message_id}} = json_response(unknown_key, 201)
    end
  end

  describe "size bounds" do
    test "a body of 10,000 emoji is accepted and 10,001 is validation_failed", ctx do
      emoji = "\u{1F600}"

      ok = %{"client_message_id" => id(), "body" => String.duplicate(emoji, 10_000)}
      assert api(ctx.u1) |> post(base(ctx.room), ok) |> json_response(201)

      chan_ok = %{"client_message_id" => id(), "body" => String.duplicate(emoji, 10_000)}
      ref = push(ctx.socket, "message:send", chan_ok)
      assert_reply ref, :ok, _reply, 5_000

      over = %{"client_message_id" => id(), "body" => String.duplicate(emoji, 10_001)}
      http = http_error(ctx, :send, over, 422)
      assert http["code"] == "validation_failed"

      assert [%{"field" => "body", "code" => "too_long", "limit" => 10_000}] =
               http["details"]["fields"]

      assert %{"code" => "validation_failed"} = channel_error(ctx, :send, over)
    end

    test "custom of 16,385 bytes is validation_failed on both transports", ctx do
      over = %{"k" => String.duplicate("x", 16_385 - 8)}
      assert byte_size(Jason.encode!(over)) == 16_385
      body = %{"client_message_id" => id(), "custom" => over}

      http = http_error(ctx, :send, body, 422)

      assert [%{"field" => "custom", "code" => "too_long", "limit" => 16_384}] =
               http["details"]["fields"]

      assert channel_error(ctx, :send, body) == http
    end

    test "custom of 16,385 bytes is refused by the admin API too", ctx do
      over = %{"k" => String.duplicate("x", 16_385 - 8)}

      conn =
        build_conn()
        |> put_req_header("authorization", "Bearer test-admin-key")
        |> post("/admin/v1/rooms/#{ctx.room.id}/messages", %{
          "type" => "system",
          "client_message_id" => id(),
          "custom" => over
        })

      assert %{"error" => %{"code" => "validation_failed", "details" => %{"fields" => fields}}} =
               json_response(conn, 422)

      assert [%{"field" => "custom", "code" => "too_long", "limit" => 16_384}] = fields
    end
  end

  describe "a malformed message id" do
    test "is message_not_found on HTTP read, edit, delete and reaction", ctx do
      read = api(ctx.u1) |> post("/api/v1/rooms/#{ctx.room.id}/read", %{"message_id" => "bad"})
      assert %{"error" => %{"code" => "message_not_found"}} = json_response(read, 404)

      edit = %{"operation_id" => id(), "expected_revision" => 1, "body" => "x"}
      reaction = %{"operation_id" => id(), "emoji" => "👍", "present" => true}

      for conn <- [
            patch(api(ctx.u1), "#{base(ctx.room)}/bad", edit),
            delete(api(ctx.u1), "#{base(ctx.room)}/bad", Map.delete(edit, "body")),
            put(api(ctx.u1), "#{base(ctx.room)}/bad/reaction", reaction)
          ] do
        assert %{"error" => %{"code" => "message_not_found"}} = json_response(conn, 404)
      end
    end

    test "is message_not_found for each channel event that takes one", ctx do
      edit = %{"operation_id" => id(), "expected_revision" => 1, "body" => "x"}
      reaction = %{"operation_id" => id(), "emoji" => "👍", "present" => true}

      events = [
        {"message:edit", edit},
        {"message:delete", edit},
        {"message:hide", %{}},
        {"reaction:set", reaction},
        {"receipt:read", %{}},
        {"receipt:delivered", %{}}
      ]

      for {event, payload} <- events, bad <- [Map.put(payload, "message_id", "bad"), payload] do
        ref = push(ctx.socket, event, bad)
        assert_reply ref, :error, error, 5_000
        assert %{"code" => "message_not_found", "status" => 404} = wire(error)
      end

      # An upper-case id is not an id either.
      ref =
        push(
          ctx.socket,
          "message:edit",
          Map.put(edit, "message_id", String.upcase(ctx.message.id))
        )

      assert_reply ref, :error, error, 5_000
      assert %{"code" => "message_not_found"} = wire(error)
      assert Repo.get!(Message, ctx.message.id).revision == 1
    end
  end
end
