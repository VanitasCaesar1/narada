defmodule Narada.Chat.RoomEvent do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "room_events" do
    field :sequence, :integer
    field :type, :string
    field :actor_id, :binary_id
    field :payload, :map, default: %{}
    field :dispatched_at, :utc_datetime_usec

    belongs_to :room, Narada.Chat.Room
    belongs_to :message, Narada.Chat.Message

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(event, attrs) do
    event
    |> cast(attrs, [
      :room_id,
      :sequence,
      :type,
      :actor_id,
      :message_id,
      :payload,
      :dispatched_at
    ])
    |> validate_required([:room_id, :sequence, :type, :payload])
    |> validate_inclusion(:type, Narada.Ledger.EventType.all())
    |> validate_number(:sequence, greater_than: 0)
    |> unique_constraint([:room_id, :sequence])
    |> check_constraint(:sequence, name: :room_events_sequence_positive)
    |> foreign_key_constraint(:room_id)
    |> foreign_key_constraint(:message_id)
  end
end
