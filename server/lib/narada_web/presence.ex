defmodule NaradaWeb.Presence do
  use Phoenix.Presence,
    otp_app: :narada,
    pubsub_server: Narada.PubSub
end
