defmodule NaradaWeb.SocketSerializer do
  @moduledoc """
  The socket serializer: `Phoenix.Socket.V2.JSONSerializer` with a `decode!/2` that never
  raises.

  The V2 serializer raises on a frame that is not JSON or not a list of five elements. The
  transport process would crash, and the client would see close code 1011 and a logged error. A
  malformed frame is the client's fault, so it is answered with close code 1007 (invalid frame
  payload data) and nothing is logged as a crash.

  `decode!/2` cannot close the socket itself: `Phoenix.Socket` calls it and expects a
  `Phoenix.Socket.Message`. A frame that does not parse becomes the sentinel message
  `invalid_frame/0`, and `NaradaWeb.UserSocket.handle_in/2` stops the socket with 1007 when it
  sees one. The socket decodes each frame once and hands the message to Phoenix with the opcode
  `:decoded`, which `decode!/2` returns unchanged. The sentinel's topic is not a channel topic,
  so a socket without that check would only answer `unmatched topic`.

  A valid frame is a JSON list of exactly five elements: `join_ref` and `ref` (a string or
  `null`), `topic` and `event` (strings) and `payload` (any JSON value). Binary frames use the
  V2 binary layout.
  """

  @behaviour Phoenix.Socket.Serializer

  alias Phoenix.Socket.{Message, V2.JSONSerializer}

  @invalid_topic "narada:invalid_frame"
  @invalid_event "invalid_frame"

  @doc "The close code of a malformed frame: invalid frame payload data."
  @spec close_code() :: 1007
  def close_code, do: 1007

  @doc "The message `decode!/2` returns for a frame that does not parse."
  @spec invalid_frame() :: Message.t()
  def invalid_frame,
    do: %Message{topic: @invalid_topic, event: @invalid_event, payload: %{}, ref: nil}

  @doc "True for the message of `invalid_frame/0`."
  @spec invalid_frame?(term()) :: boolean()
  def invalid_frame?(%Message{topic: @invalid_topic, event: @invalid_event}), do: true
  def invalid_frame?(_message), do: false

  @impl true
  defdelegate fastlane!(broadcast), to: JSONSerializer

  @impl true
  defdelegate encode!(message), to: JSONSerializer

  @impl true
  def decode!(raw_message, opts) do
    case Keyword.fetch(opts, :opcode) do
      {:ok, :text} -> decode_text(raw_message)
      {:ok, :binary} -> decode_binary(raw_message, opts)
      {:ok, :decoded} when is_struct(raw_message, Message) -> raw_message
      _ -> invalid_frame()
    end
  end

  defp decode_text(raw_message) when is_binary(raw_message) do
    case Phoenix.json_library().decode(raw_message) do
      {:ok, [join_ref, ref, topic, event, payload]}
      when (is_nil(join_ref) or is_binary(join_ref)) and (is_nil(ref) or is_binary(ref)) and
             is_binary(topic) and is_binary(event) ->
        %Message{topic: topic, event: event, payload: payload, ref: ref, join_ref: join_ref}

      _ ->
        invalid_frame()
    end
  end

  defp decode_text(_raw_message), do: invalid_frame()

  defp decode_binary(raw_message, opts) do
    JSONSerializer.decode!(raw_message, opts)
  rescue
    _ -> invalid_frame()
  end
end
