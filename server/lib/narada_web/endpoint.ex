defmodule NaradaWeb.Endpoint do
  use Phoenix.Endpoint, otp_app: :narada

  @session_options [
    store: :cookie,
    key: "_narada_key",
    signing_salt: "551Mdi0l",
    same_site: "Lax"
  ]

  plug NaradaWeb.Plugs.ForceSSL

  socket "/socket", NaradaWeb.UserSocket,
    auth_token: true,
    longpoll: false,
    websocket: [
      serializer: [{Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}],
      max_frame_size: 262_144
    ]

  plug NaradaWeb.CORS
  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  # JSON only, no `pass`: any other body content type raises
  # `Plug.Parsers.UnsupportedMediaTypeError` (415), and a larger body 413.
  plug Plug.Parsers,
    parsers: [:json],
    length: 1_000_000,
    json_decoder: Phoenix.json_library()

  plug Plug.Head
  plug NaradaWeb.Router

  @doc "The cookie session options; only the `/dev` pipeline of the router uses them."
  def session_options, do: @session_options
end
