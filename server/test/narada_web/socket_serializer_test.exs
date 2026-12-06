defmodule NaradaWeb.SocketSerializerTest do
  @moduledoc """
  A malformed frame closes the socket with 1007, and the endpoint keeps serving. The socket
  tests speak the WebSocket protocol over a TCP connection to the endpoint, served by Bandit on
  a free port.
  """
  use NaradaWeb.ConnCase, async: false

  alias Narada.SocketTicket
  alias NaradaWeb.SocketSerializer
  alias Phoenix.Socket.Message

  @moduletag :capture_log

  describe "decode!/2" do
    test "decodes a text frame of five elements" do
      frame = ~s(["1","2","room:1","phx_join",{"a":1}])

      assert %Message{
               join_ref: "1",
               ref: "2",
               topic: "room:1",
               event: "phx_join",
               payload: %{"a" => 1}
             } = SocketSerializer.decode!(frame, opcode: :text)

      assert %Message{join_ref: nil, ref: nil} =
               SocketSerializer.decode!(~s([null,null,"t","e",[]]), opcode: :text)
    end

    test "a frame that does not parse is the invalid-frame message, and nothing raises" do
      bad = [
        "",
        "not json",
        "{}",
        "null",
        "[]",
        "[1,2,3]",
        ~s([null,null,"t","e"]),
        ~s([null,null,"t","e",{},1]),
        ~s([null,null,1,"e",{}]),
        ~s([null,null,"t",["e"],{}]),
        ~s([1,null,"t","e",{}]),
        <<0xFF, 0xFE>>,
        ~s(["a\xFF",null,"t","e",{}]),
        String.duplicate("[", 100_000)
      ]

      for frame <- bad do
        message = SocketSerializer.decode!(frame, opcode: :text)
        assert SocketSerializer.invalid_frame?(message), inspect(frame)
      end

      for frame <- [<<>>, <<0>>, <<0, 255, 255, 255, 255, 1>>, "garbage"] do
        assert SocketSerializer.invalid_frame?(SocketSerializer.decode!(frame, opcode: :binary))
      end
    end

    test "a binary push frame decodes as in the V2 serializer" do
      frame = <<0::8, 1::8, 1::8, 4::8, 5::8, "1", "2", "room", "event", "data">>

      assert %Message{
               join_ref: "1",
               ref: "2",
               topic: "room",
               event: "event",
               payload: {:binary, "data"}
             } = SocketSerializer.decode!(frame, opcode: :binary)
    end

    test "encoding is the V2 serializer's" do
      broadcast = %Phoenix.Socket.Broadcast{topic: "t", event: "e", payload: %{"a" => 1}}

      assert SocketSerializer.fastlane!(broadcast) ==
               Phoenix.Socket.V2.JSONSerializer.fastlane!(broadcast)

      reply = %Phoenix.Socket.Reply{
        topic: "t",
        ref: "1",
        join_ref: "1",
        status: :ok,
        payload: %{}
      }

      assert SocketSerializer.encode!(reply) == Phoenix.Socket.V2.JSONSerializer.encode!(reply)
    end
  end

  describe "the socket" do
    setup do
      bandit =
        start_supervised!(
          {Bandit,
           plug: NaradaWeb.Endpoint, scheme: :http, ip: :loopback, port: 0, startup_log: false}
        )

      {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)

      user_id = Ecto.UUID.generate()
      device = device_fixture(user_id)
      {ticket, _expires_at} = SocketTicket.issue(user_id, device.id)
      %{port: port, ticket: ticket}
    end

    test "closes with 1007 on a malformed frame, and the endpoint keeps serving", ctx do
      frames = [
        {:text, "not json"},
        {:text, "{}"},
        {:text, ~s([null,null,"phoenix","heartbeat"])},
        {:text, ~s([null,null,"phoenix","heartbeat",{},1])},
        {:text, ~s([null,null,5,"heartbeat",{}])},
        {:binary, <<1, 2, 3>>}
      ]

      for {opcode, payload} <- frames do
        socket = connect(ctx)
        assert {:close, 1007} == roundtrip(socket, opcode, payload), inspect(payload)
        :gen_tcp.close(socket)
      end

      # The next connection still works: a heartbeat gets its reply.
      socket = connect(ctx)
      heartbeat = ~s([null,"7","phoenix","heartbeat",{}])
      assert {:text, reply} = roundtrip(socket, :text, heartbeat)
      assert [nil, "7", "phoenix", "phx_reply", %{"status" => "ok"}] = Jason.decode!(reply)
      :gen_tcp.close(socket)
    end

    test "a well-formed frame before and after keeps the same socket open", ctx do
      socket = connect(ctx)
      heartbeat = ~s([null,"1","phoenix","heartbeat",{}])
      assert {:text, _reply} = roundtrip(socket, :text, heartbeat)
      assert {:text, _reply} = roundtrip(socket, :text, ~s([null,"2","phoenix","heartbeat",{}]))
      assert {:close, 1007} == roundtrip(socket, :text, "[1]")
      :gen_tcp.close(socket)
    end
  end

  # A minimal WebSocket client: the upgrade, masked client frames and unmasked server frames.

  defp connect(%{port: port, ticket: ticket}) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false])
    token = Base.url_encode64(ticket, padding: false)

    :ok =
      :gen_tcp.send(socket, [
        "GET /socket/websocket?vsn=2.0.0 HTTP/1.1\r\n",
        "Host: 127.0.0.1\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n",
        "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n",
        "Sec-WebSocket-Protocol: phoenix, base64url.bearer.phx.#{token}\r\n\r\n"
      ])

    {:ok, response} = :gen_tcp.recv(socket, 0, 5_000)
    assert response =~ "101"
    socket
  end

  defp roundtrip(socket, opcode, payload) do
    :ok = :gen_tcp.send(socket, client_frame(opcode, payload))
    read_frame(socket)
  end

  defp client_frame(opcode, payload) do
    code = if opcode == :text, do: 1, else: 2
    mask = :crypto.strong_rand_bytes(4)
    size = byte_size(payload)
    <<1::1, 0::3, code::4, 1::1, size::7, mask::binary, mask(payload, mask)::binary>>
  end

  defp mask(payload, mask) do
    key = :binary.copy(mask, div(byte_size(payload), 4) + 1)
    :crypto.exor(payload, binary_part(key, 0, byte_size(payload)))
  end

  defp read_frame(socket) do
    {:ok, <<_fin::1, _rsv::3, opcode::4, 0::1, size::7, rest::binary>>} =
      :gen_tcp.recv(socket, 0, 5_000)

    payload = read_payload(socket, rest, size)

    case opcode do
      1 ->
        {:text, payload}

      8 ->
        <<code::16, _reason::binary>> = payload
        {:close, code}
    end
  end

  defp read_payload(_socket, data, size) when byte_size(data) >= size,
    do: binary_part(data, 0, size)

  defp read_payload(socket, data, size) do
    {:ok, more} = :gen_tcp.recv(socket, 0, 5_000)
    read_payload(socket, data <> more, size)
  end
end
