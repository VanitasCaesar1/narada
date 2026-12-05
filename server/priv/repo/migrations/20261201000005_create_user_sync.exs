defmodule Narada.Repo.Migrations.CreateUserSync do
  use Ecto.Migration

  def change do
    create table(:user_sync_states, primary_key: false) do
      add :user_id, :binary_id, primary_key: true
      add :high_water_sequence, :bigint, null: false, default: 0
      add :floor_sequence, :bigint, null: false, default: 1

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:user_sync_states, :user_sync_state_bounds,
             check:
               "high_water_sequence >= 0 AND floor_sequence >= 1 AND floor_sequence <= high_water_sequence + 1"
           )

    create table(:user_sync_events, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, :binary_id, null: false
      add :sequence, :bigint, null: false
      add :room_id, references(:rooms, type: :binary_id, on_delete: :nilify_all)
      add :type, :string, null: false
      add :payload, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:user_sync_events, [:user_id, :sequence])
    create index(:user_sync_events, [:user_id, :room_id, :sequence])

    create constraint(:user_sync_events, :user_sync_event_sequence_positive,
             check: "sequence >= 1"
           )
  end
end
