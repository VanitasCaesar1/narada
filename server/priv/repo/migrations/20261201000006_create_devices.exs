defmodule Narada.Repo.Migrations.CreateDevices do
  use Ecto.Migration

  def change do
    create table(:registered_devices, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :user_id, :binary_id, null: false
      add :installation_id, :string, null: false
      add :platform, :string, null: false
      add :push_token, :string
      add :metadata, :map, null: false, default: %{}
      add :last_applied_sync_sequence, :bigint, null: false, default: 0
      add :delivered_room_sequences, :map, null: false, default: %{}
      add :revoked_at, :utc_datetime_usec
      add :last_seen_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:registered_devices, [:user_id, :installation_id])
    create index(:registered_devices, [:user_id], where: "revoked_at IS NULL")

    create constraint(:registered_devices, :registered_devices_sync_sequence_nonnegative,
             check: "last_applied_sync_sequence >= 0"
           )
  end
end
