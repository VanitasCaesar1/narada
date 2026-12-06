defmodule Bench.Frame do
  @moduledoc """
  Phoenix V2 frames: the JSON array `[join_ref, ref, topic, event, payload]`.

  `join_ref` and `ref` are strings chosen by the client (`nil` for the heartbeat's join ref and
  for server pushes).
  """

  @type t :: %{
          join_ref: String.t() | nil,
          ref: String.t() | nil,
          topic: String.t(),
          event: String.t(),
          payload: term()
        }

  @doc "Encodes a frame as compact JSON."
  @spec encode(String.t() | nil, String.t() | nil, String.t(), String.t(), map()) :: String.t()
  def encode(join_ref, ref, topic, event, payload),
    do: Jason.encode!([join_ref, ref, topic, event, payload])

  @doc "The heartbeat frame."
  @spec heartbeat(String.t()) :: String.t()
  def heartbeat(ref), do: encode(nil, ref, "phoenix", "heartbeat", %{})

  @doc "Decodes a frame from JSON text."
  @spec decode(String.t()) :: {:ok, t()} | {:error, :invalid_frame}
  def decode(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, [join_ref, ref, topic, event, payload]}
      when (is_binary(join_ref) or is_nil(join_ref)) and (is_binary(ref) or is_nil(ref)) and
             is_binary(topic) and is_binary(event) ->
        {:ok, %{join_ref: join_ref, ref: ref, topic: topic, event: event, payload: payload}}

      _ ->
        {:error, :invalid_frame}
    end
  end

  @doc """
  The subprotocol header value that carries a socket ticket: `phoenix` and
  `base64url.bearer.phx.<base64url(ticket)>`, URL-safe alphabet without padding.
  """
  @spec subprotocols(String.t()) :: String.t()
  def subprotocols(ticket),
    do: "phoenix, base64url.bearer.phx." <> Base.url_encode64(ticket, padding: false)
end
