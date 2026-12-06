defmodule NaradaWeb.ServerJSON do
  @moduledoc """
  The `server` shape of `GET /api/v1/server`: contract versions, what this deployment has
  switched on (`features`) and every limit.
  """

  alias Narada.{Limits, Storage}

  @api_version 1
  @protocol_versions [1]
  # Grows by one with each additive contract change inside v1; see docs/changelog.md.
  @feature_level 5

  @type limits :: %{
          upload_max_bytes: pos_integer(),
          upload_allowed_types: [String.t()],
          message_body_max: pos_integer(),
          message_custom_max_bytes: pos_integer(),
          http_body_max_bytes: pos_integer(),
          max_room_members: pos_integer(),
          presence_query_max_user_ids: pos_integer(),
          history_limit_max: pos_integer(),
          socket_max_frame_bytes: pos_integer(),
          socket_max_channels: pos_integer(),
          rate_limits: %{
            send: non_neg_integer(),
            reaction: non_neg_integer(),
            upload: non_neg_integer(),
            typing: non_neg_integer(),
            read: non_neg_integer(),
            write: non_neg_integer(),
            sync: non_neg_integer(),
            socket_ticket: non_neg_integer(),
            receipt: non_neg_integer(),
            presence: non_neg_integer()
          }
        }

  @type features :: %{attachments: %{enabled: boolean()}}

  @type t :: %{
          api_version: pos_integer(),
          protocol_versions: [pos_integer()],
          feature_level: pos_integer(),
          server_version: String.t(),
          features: features(),
          limits: limits()
        }

  @spec server() :: t()
  def server do
    %{
      api_version: @api_version,
      protocol_versions: @protocol_versions,
      feature_level: @feature_level,
      server_version: to_string(Application.spec(:narada, :vsn)),
      features: features(),
      limits: %{
        upload_max_bytes: Limits.upload_max_bytes(),
        upload_allowed_types: Limits.upload_allowed_types(),
        message_body_max: Limits.message_body_max(),
        message_custom_max_bytes: Limits.message_custom_max_bytes(),
        http_body_max_bytes: Limits.http_body_max_bytes(),
        max_room_members: Limits.max_room_members(),
        presence_query_max_user_ids: Limits.presence_query_max_user_ids(),
        history_limit_max: Limits.history_limit_max(),
        socket_max_frame_bytes: Limits.socket_max_frame_bytes(),
        socket_max_channels: Limits.socket_max_channels(),
        rate_limits: Map.take(Limits.rate_limits(), Limits.rate_limit_actions())
      }
    }
  end

  # A key appears only once the server can do what it describes; a client treats a missing key
  # as "not available". Later stages add `push` and `calls`.
  @spec features() :: features()
  def features, do: %{attachments: %{enabled: Storage.configured?()}}

  # `render/3` entry point.
  def show(_assigns), do: %{data: server()}
end
