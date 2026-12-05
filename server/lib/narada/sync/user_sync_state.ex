defmodule Narada.Sync.UserSyncState do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:user_id, :binary_id, autogenerate: false}

  schema "user_sync_states" do
    field :high_water_sequence, :integer, default: 0
    field :floor_sequence, :integer, default: 1
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(state, attrs) do
    state
    |> cast(attrs, [:user_id, :high_water_sequence, :floor_sequence])
    |> validate_required([:user_id, :high_water_sequence, :floor_sequence])
    |> validate_number(:high_water_sequence, greater_than_or_equal_to: 0)
    |> validate_number(:floor_sequence, greater_than_or_equal_to: 1)
    |> check_constraint(:floor_sequence, name: :user_sync_state_bounds)
  end
end
