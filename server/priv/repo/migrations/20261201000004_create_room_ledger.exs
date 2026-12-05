defmodule Narada.Repo.Migrations.CreateRoomLedger do
  use Ecto.Migration

  def change do
    create table(:room_events, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :sequence, :bigint, null: false
      add :type, :string, null: false
      add :actor_id, :binary_id
      add :message_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
      add :payload, :map, null: false, default: %{}
      add :dispatched_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:room_events, [:room_id, :sequence])
    create index(:room_events, [:room_id, :dispatched_at, :sequence])
    create index(:room_events, [:message_id])

    create constraint(:room_events, :room_events_sequence_positive, check: "sequence >= 1")

    create table(:client_operations, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :actor_id, :binary_id, null: false
      add :operation_id, :binary_id, null: false
      add :operation_type, :string, null: false
      add :request_fingerprint, :string, null: false
      add :event_sequence, :bigint, null: false
      add :message_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
      add :result, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:client_operations, [:room_id, :actor_id, :operation_id],
             name: :client_operations_room_actor_operation_index
           )

    create index(:client_operations, [:message_id])

    create constraint(:client_operations, :client_operations_event_sequence_positive,
             check: "event_sequence >= 1"
           )

    create constraint(:client_operations, :client_operations_fingerprint_sha256,
             check: "request_fingerprint ~ '^[0-9a-f]{64}$'"
           )
  end
end
