defmodule Narada.Presence.Intent do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:user_id, :binary_id, autogenerate: false}
  @intents ~w(online idle dnd offline)

  schema "presence_intents" do
    field :intent, :string
    field :version, :integer

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(intent, attrs) do
    intent
    |> cast(attrs, [:user_id, :intent, :version])
    |> validate_required([:user_id, :intent, :version])
    |> validate_inclusion(:intent, @intents)
    |> validate_number(:version, greater_than: 0)
    |> check_constraint(:intent, name: :presence_intents_intent_check)
    |> check_constraint(:version, name: :presence_intents_version_check)
    |> unique_constraint(:user_id, name: :presence_intents_pkey)
  end
end
