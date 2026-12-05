defmodule Narada.Repo.Migrations.CreateMessages do
  use Ecto.Migration

  def up do
    create table(:messages, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :sender_id, :binary_id, null: false
      add :body, :text
      add :type, :string, null: false, default: "text"
      add :custom, :map, null: false, default: %{}
      add :silent, :boolean, null: false, default: false
      add :reply_to_id, :binary_id
      add :edited_at, :utc_datetime_usec
      add :deleted_at, :utc_datetime_usec
      add :client_message_id, :binary_id
      add :sequence, :bigint
      add :revision, :integer
      add :last_event_sequence, :bigint
      add :request_fingerprint, :string

      timestamps(type: :utc_datetime_usec)
    end

    create index(:messages, [:room_id, :inserted_at])

    create unique_index(:messages, [:id, :room_id], name: :messages_id_room_id_index)

    # A reply must point at a message in the same room.
    execute """
    ALTER TABLE messages
    ADD CONSTRAINT messages_reply_to_same_room_fkey
    FOREIGN KEY (reply_to_id, room_id)
    REFERENCES messages(id, room_id)
    ON DELETE SET NULL (reply_to_id)
    """

    create unique_index(:messages, [:room_id, :sender_id, :client_message_id],
             where: "client_message_id IS NOT NULL",
             name: :messages_room_sender_client_message_id_index
           )

    create index(:messages, [:room_id, :inserted_at, :id],
             name: :messages_room_inserted_at_id_index
           )

    create unique_index(:messages, [:room_id, :sequence],
             where: "sequence IS NOT NULL",
             name: :messages_room_sequence_index
           )

    create index(:messages, [:room_id, :sequence, :id], name: :messages_room_sequence_id_index)

    execute("CREATE EXTENSION IF NOT EXISTS pg_trgm")

    execute("""
    CREATE INDEX messages_body_trgm_index
    ON messages USING gin (body gin_trgm_ops)
    WHERE body IS NOT NULL
    """)

    create constraint(:messages, :messages_revision_positive,
             check: "revision IS NULL OR revision >= 1"
           )

    create constraint(:messages, :messages_ledger_fields_complete,
             check:
               "(sequence IS NULL AND revision IS NULL AND last_event_sequence IS NULL AND request_fingerprint IS NULL) OR (sequence >= 1 AND revision >= 1 AND last_event_sequence >= sequence AND request_fingerprint ~ '^[0-9a-f]{64}$')"
           )

    create table(:message_hides, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, :binary_id, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:message_hides, [:message_id, :user_id])

    create table(:reactions, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, :binary_id, null: false
      add :emoji, :string, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:reactions, [:message_id, :user_id, :emoji])

    create table(:receipts, primary_key: false) do
      add :id, :binary_id, primary_key: true

      add :message_id, references(:messages, type: :binary_id, on_delete: :delete_all),
        null: false

      add :user_id, :binary_id, null: false
      add :delivered_at, :utc_datetime_usec
      add :read_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:receipts, [:message_id, :user_id])
  end

  def down do
    drop table(:receipts)
    drop table(:reactions)
    drop table(:message_hides)
    drop table(:messages)
  end
end
