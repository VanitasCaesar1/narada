defmodule Narada.Chat.Receipt do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "receipts" do
    field :user_id, :binary_id
    field :delivered_at, :utc_datetime_usec
    field :read_at, :utc_datetime_usec
    belongs_to :message, Narada.Chat.Message
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(receipt, attrs) do
    receipt
    |> cast(attrs, [:message_id, :user_id, :delivered_at, :read_at])
    |> validate_required([:message_id, :user_id])
    |> unique_constraint([:message_id, :user_id])
  end
end
