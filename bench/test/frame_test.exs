defmodule Bench.FrameTest do
  use ExUnit.Case, async: true

  alias Bench.Frame

  test "encodes a join as a compact V2 array" do
    json = Frame.encode("1", "1", "room:abc", "phx_join", %{})
    assert json == ~s(["1","1","room:abc","phx_join",{}])
  end

  test "the heartbeat has no join ref and the phoenix topic" do
    assert Jason.decode!(Frame.heartbeat("7")) == [nil, "7", "phoenix", "heartbeat", %{}]
  end

  test "decodes a reply and a server push" do
    reply = ~s(["1","1","inbox:u","phx_reply",{"status":"ok","response":{}}])

    assert {:ok, %{join_ref: "1", ref: "1", topic: "inbox:u", event: "phx_reply"} = frame} =
             Frame.decode(reply)

    assert frame.payload == %{"status" => "ok", "response" => %{}}

    push = ~s([null,null,"room:r","room.event",{"type":"message.created"}])
    assert {:ok, %{join_ref: nil, ref: nil, event: "room.event"}} = Frame.decode(push)
  end

  test "encode and decode round-trip" do
    payload = %{"message_id" => "m", "nested" => %{"a" => [1, 2]}}
    json = Frame.encode("3", "9", "room:r", "receipt:read", payload)

    assert {:ok, %{join_ref: "3", ref: "9", topic: "room:r", event: "receipt:read"} = frame} =
             Frame.decode(json)

    assert frame.payload == payload
  end

  test "refuses anything that is not a five element frame" do
    for text <- ["{}", "[]", ~s(["1","2","t","e"]), ~s([1,"2","t","e",{}]), "nope"] do
      assert Frame.decode(text) == {:error, :invalid_frame}
    end
  end

  test "the ticket subprotocol is phoenix plus the unpadded URL-safe ticket" do
    ticket = "a?b>c~d"
    header = Frame.subprotocols(ticket)
    assert ["phoenix", "base64url.bearer.phx." <> encoded] = String.split(header, ", ")
    refute encoded =~ "="
    assert Base.url_decode64!(encoded, padding: false) == ticket
  end
end
