defmodule Narada.Limits do
  @moduledoc """
  Every size and rate bound in one place, as `GET /api/v1/server` reports them.

  Protocol ceilings are constants. Deployment limits (upload size and types, rate limits)
  come from the environment through `Narada.Config`, are read on every call with
  `Application.get_env/3`, and fall back to the defaults below, so a test changes one with
  `Application.put_env/3`.
  """

  @upload_max_bytes 25 * 1024 * 1024
  @upload_allowed_types ~w(
    image/jpeg image/png image/webp image/gif image/heic image/heif
    video/mp4 video/quicktime video/webm
    audio/mp4 audio/mpeg audio/aac audio/ogg audio/webm audio/wav
    application/pdf text/plain application/zip
    application/vnd.openxmlformats-officedocument.wordprocessingml.document
    application/vnd.openxmlformats-officedocument.spreadsheetml.sheet
    application/vnd.openxmlformats-officedocument.presentationml.presentation
  )
  @rate_limits %{
    send: 40,
    reaction: 60,
    upload: 20,
    typing: 60,
    read: 600,
    write: 120,
    sync: 120,
    socket_ticket: 30,
    receipt: 600,
    presence: 60
  }

  @doc "The actions that have a rate limit."
  @spec rate_limit_actions() :: [atom()]
  def rate_limit_actions,
    do: [
      :send,
      :reaction,
      :upload,
      :typing,
      :read,
      :write,
      :sync,
      :socket_ticket,
      :receipt,
      :presence
    ]

  @doc "The largest upload, in bytes."
  @spec upload_max_bytes() :: pos_integer()
  def upload_max_bytes, do: uploads(:max_bytes) || @upload_max_bytes

  @doc "The allowed upload content types, or `[\"*\"]` when any type is allowed."
  @spec upload_allowed_types() :: [String.t()]
  def upload_allowed_types, do: uploads(:allowed_types) || @upload_allowed_types

  @doc "The built-in list of allowed upload content types."
  @spec default_upload_allowed_types() :: [String.t()]
  def default_upload_allowed_types, do: @upload_allowed_types

  @doc "Requests per minute, per user and node, for each action. `0` means no limit."
  @spec rate_limits() :: %{atom() => non_neg_integer()}
  def rate_limits do
    configured = :narada |> Application.get_env(Narada.RateLimit, []) |> Keyword.get(:limits, %{})
    Map.merge(@rate_limits, configured)
  end

  @spec rate_limit(atom()) :: non_neg_integer()
  def rate_limit(action), do: Map.fetch!(rate_limits(), action)

  @doc "Members a room may hold. Fixed."
  @spec max_room_members() :: pos_integer()
  def max_room_members, do: 100

  @doc "User ids one presence `query` may carry."
  @spec presence_query_max_user_ids() :: pos_integer()
  def presence_query_max_user_ids, do: 80

  @doc "The longest message `body`, in Unicode code points."
  @spec message_body_max() :: pos_integer()
  def message_body_max, do: 10_000

  @doc "The largest message `custom`, as its compact JSON encoding in bytes."
  @spec message_custom_max_bytes() :: pos_integer()
  def message_custom_max_bytes, do: 16_384

  @doc "The largest request body, in bytes."
  @spec http_body_max_bytes() :: pos_integer()
  def http_body_max_bytes, do: 1_000_000

  @doc "The largest `limit` of a history or room events page."
  @spec history_limit_max() :: pos_integer()
  def history_limit_max, do: 100

  @doc "The largest inbound socket frame, in bytes."
  @spec socket_max_frame_bytes() :: pos_integer()
  def socket_max_frame_bytes, do: 262_144

  @doc "The most channels one socket may join."
  @spec socket_max_channels() :: pos_integer()
  def socket_max_channels, do: 100

  defp uploads(key), do: :narada |> Application.get_env(:uploads, []) |> Keyword.get(key)
end
