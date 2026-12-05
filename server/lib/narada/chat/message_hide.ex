defmodule Narada.Chat.MessageHide do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "message_hides" do
    field :user_id, :binary_id
    belongs_to :message, Narada.Chat.Message
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(hide, attrs) do
    hide
    |> cast(attrs, [:message_id, :user_id])
    |> validate_required([:message_id, :user_id])
    |> unique_constraint([:message_id, :user_id])
  end
end
