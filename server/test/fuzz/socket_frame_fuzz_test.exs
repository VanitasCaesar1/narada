defmodule Narada.SocketFrameFuzzTest do
  @moduledoc """
  Arbitrary frames for the socket's parser. `NaradaWeb.SocketSerializer.decode!/2` never raises:
  it returns the message of a well-formed frame, or the invalid-frame message, and
  `NaradaWeb.UserSocket.handle_in/2` closes a socket that receives the latter with 1007.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Narada.Fuzz
  alias NaradaWeb.{SocketSerializer, UserSocket}
  alias Phoenix.Socket.Message

  @moduletag :fuzz
  @moduletag :capture_log
  # `FUZZ_RUNS=10000` takes minutes; the CI job has its own limit.
  @moduletag timeout: :infinity

  # Frames that name no channel topic, so no frame joins a channel or touches the database.
  @channel_prefixes ~w(room: inbox: presence:)

  defp topic do
    Fuzz.text(valid: true)
    |> StreamData.filter(fn text -> not String.starts_with?(text, @channel_prefixes) end)
    |> StreamData.map(&("t:" <> &1))
  end

  defp ref, do: StreamData.one_of([StreamData.constant(nil), Fuzz.text(valid: true)])

  # A list of five elements of the right types, encoded as JSON.
  defp well_formed do
    gen all(
          join_ref <- ref(),
          ref <- ref(),
          topic <- topic(),
          event <-
            StreamData.one_of([
              Fuzz.text(valid: true),
              StreamData.member_of(["phx_join", "phx_leave", "heartbeat"])
            ]),
          payload <- Fuzz.any_value(valid: true)
        ) do
      {[join_ref, ref, topic, event, payload],
       Jason.encode!([join_ref, ref, topic, event, payload])}
    end
  end

  # A list of any length and element types, as JSON, and bytes that are not JSON.
  defp arbitrary_text_frame do
    StreamData.frequency([
      {4,
       gen all(list <- StreamData.list_of(Fuzz.any_value(valid: true), max_length: 8)) do
         Jason.encode!(list)
       end},
      {2, StreamData.map(Fuzz.any_value(valid: true), &Jason.encode!/1)},
      {2, Fuzz.text()},
      {1, StreamData.binary(max_length: 64)},
      {1, StreamData.map(Fuzz.deep_value(), &Jason.encode!/1)}
    ])
  end

  defp state(serializer \\ SocketSerializer) do
    socket = %Phoenix.Socket{
      endpoint: NaradaWeb.Endpoint,
      handler: UserSocket,
      serializer: serializer,
      transport: :websocket,
      transport_pid: self(),
      pubsub_server: Narada.PubSub,
      assigns: %{user_id: Ecto.UUID.generate(), device_id: Ecto.UUID.generate()}
    }

    {%{channels: %{}, channels_inverse: %{}}, socket}
  end

  property "decode!/2 returns a message for any text frame and never raises" do
    check all(frame <- arbitrary_text_frame(), max_runs: Fuzz.runs()) do
      assert %Message{} = message = SocketSerializer.decode!(frame, opcode: :text)

      if not SocketSerializer.invalid_frame?(message) do
        assert [_, _, _, _, _] = Jason.decode!(frame)
        assert is_binary(message.topic) and is_binary(message.event)
      end
    end
  end

  property "a well-formed frame decodes to its five elements" do
    check all(
            {[join_ref, ref, topic, event, payload], frame} <- well_formed(),
            max_runs: Fuzz.runs()
          ) do
      assert %Message{
               join_ref: ^join_ref,
               ref: ^ref,
               topic: ^topic,
               event: ^event,
               payload: decoded
             } = SocketSerializer.decode!(frame, opcode: :text)

      assert decoded == Jason.decode!(Jason.encode!(payload))
    end
  end

  property "a frame that is not a list of five elements is the invalid-frame message" do
    check all(
            list <- StreamData.list_of(Fuzz.any_value(valid: true), max_length: 8),
            length(list) != 5,
            max_runs: Fuzz.runs()
          ) do
      frame = Jason.encode!(list)
      assert SocketSerializer.invalid_frame?(SocketSerializer.decode!(frame, opcode: :text))
    end
  end

  property "decode!/2 returns a message for any binary frame and any raw bytes" do
    check all(
            bytes <- StreamData.binary(max_length: 80),
            opcode <- StreamData.member_of([:text, :binary]),
            max_runs: Fuzz.runs()
          ) do
      assert %Message{} = SocketSerializer.decode!(bytes, opcode: opcode)
    end
  end

  property "decode!/2 returns a message for any binary push frame with wrong sizes" do
    check all(
            sizes <- StreamData.list_of(StreamData.integer(0..255), length: 4),
            rest <- StreamData.binary(max_length: 40),
            max_runs: Fuzz.runs()
          ) do
      [a, b, c, d] = sizes
      frame = <<0::8, a::8, b::8, c::8, d::8, rest::binary>>
      assert %Message{} = SocketSerializer.decode!(frame, opcode: :binary)
    end
  end

  property "UserSocket.handle_in/2 closes with 1007 on an invalid frame, and otherwise answers" do
    check all(
            frame <-
              StreamData.one_of([
                arbitrary_text_frame(),
                StreamData.map(well_formed(), &elem(&1, 1))
              ]),
            max_runs: Fuzz.runs()
          ) do
      state = state()
      message = SocketSerializer.decode!(frame, opcode: :text)

      case UserSocket.handle_in({frame, [opcode: :text]}, state) do
        {:stop, :normal, 1007, ^state} ->
          assert SocketSerializer.invalid_frame?(message)

        {:reply, _status, {:text, _payload}, _state} ->
          refute SocketSerializer.invalid_frame?(message)

        {:ok, _state} ->
          refute SocketSerializer.invalid_frame?(message)
      end
    end
  end
end
