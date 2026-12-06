defmodule NaradaWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :narada

  @session_options [
    store: :cookie,
    key: "_narada_key",
    signing_salt: "551Mdi0l",
    same_site: "Lax"
  ]

  @max_frame_bytes Narada.Limits.socket_max_frame_bytes()
  @http_body_max_bytes Narada.Limits.http_body_max_bytes()

  plug NaradaWeb.Plugs.ForceSSL

  socket "/socket", NaradaWeb.UserSocket,
    auth_token: true,
    longpoll: false,
    websocket: [
      serializer: [{Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}],
      max_frame_size: @max_frame_bytes
    ]

  plug NaradaWeb.CORS
  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  # JSON only, no `pass`: any other body content type raises
  # `Plug.Parsers.UnsupportedMediaTypeError` (415), and a larger body 413.
  plug Plug.Parsers,
    parsers: [:json],
    length: @http_body_max_bytes,
    json_decoder: Phoenix.json_library()

  plug Plug.Head
  plug NaradaWeb.Router

  @doc "The cookie session options; only the `/dev` pipeline of the router uses them."
  def session_options, do: @session_options
end
