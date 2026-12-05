defmodule Narada.Repo do
  use Ecto.Repo,
    otp_app: :narada,
    adapter: Ecto.Adapters.Postgres
end
