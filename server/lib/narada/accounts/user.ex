defmodule Narada.Accounts.User do
  @moduledoc "A user, identified by the token issuer and subject."
  use Ecto.Schema

  @primary_key {:id, :binary_id, autogenerate: true}

  schema "users" do
    field :issuer, :string
    field :subject, :string
    field :display_name, :string
    field :avatar_url, :string
    field :status, :string, default: "active"

    timestamps(type: :utc_datetime_usec)
  end
end
