defmodule Narada.Sync.UserSyncEvent do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "user_sync_events" do
    field :user_id, :binary_id
    field :sequence, :integer
    field :type, :string
    field :payload, :map, default: %{}
    belongs_to :room, Narada.Chat.Room
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def changeset(event, attrs) do
    event
    |> cast(attrs, [:user_id, :sequence, :room_id, :type, :payload])
    |> validate_required([:user_id, :sequence, :type, :payload])
    |> validate_number(:sequence, greater_than: 0)
    |> unique_constraint([:user_id, :sequence])
    |> foreign_key_constraint(:room_id)
    |> check_constraint(:sequence, name: :user_sync_event_sequence_positive)
  end
end
