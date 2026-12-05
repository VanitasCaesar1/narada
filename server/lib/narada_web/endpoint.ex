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
    websocket: true,
    longpoll: false

  plug NaradaWeb.CORS
  plug Plug.RequestId
  plug Plug.Telemetry, event_prefix: [:phoenix, :endpoint]

  plug Plug.Parsers,
    parsers: [:urlencoded, :multipart, :json],
    pass: ["*/*"],
    json_decoder: Phoenix.json_library()

  plug Plug.MethodOverride
  plug Plug.Head
  plug Plug.Session, @session_options
  plug NaradaWeb.Router
end
