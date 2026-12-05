defmodule Narada.Repo.Migrations.CreateAttachments do
  use Ecto.Migration

  def change do
    create table(:upload_sessions, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :user_id, :binary_id, null: false
      add :storage_key, :string, null: false
      add :filename, :string, null: false
      add :content_type, :string, null: false
      add :size_bytes, :bigint, null: false
      add :checksum_sha256, :string, null: false
      add :checksum_md5, :string, null: false
      add :metadata, :map, null: false, default: %{}
      add :retention_policy, :string, null: false
      add :state, :string, null: false, default: "allocated"
      add :expires_at, :utc_datetime_usec
      add :verified_at, :utc_datetime_usec
      add :abandoned_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:upload_sessions, [:storage_key])
    create index(:upload_sessions, [:state, :expires_at])
    create index(:upload_sessions, [:room_id, :user_id])

    create constraint(:upload_sessions, :upload_sessions_size,
             check: "size_bytes > 0 AND size_bytes <= 26214400"
           )

    create constraint(:upload_sessions, :upload_sessions_checksum,
             check: "checksum_sha256 IS NULL OR checksum_sha256 ~ '^[0-9a-f]{64}$'"
           )

    create constraint(:upload_sessions, :upload_sessions_checksum_md5,
             check: "checksum_md5 IS NULL OR checksum_md5 ~ '^[0-9a-f]{32}$'"
           )

    create table(:attachments, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :upload_session_id, references(:upload_sessions, type: :binary_id), null: false
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :message_id, references(:messages, type: :binary_id, on_delete: :nilify_all)
      add :owner_id, :binary_id, null: false
      add :storage_key, :string, null: false
      add :filename, :string, null: false
      add :content_type, :string, null: false
      add :size_bytes, :bigint, null: false
      add :checksum_sha256, :string, null: false
      add :metadata, :map, null: false, default: %{}
      add :retention_policy, :string, null: false
      add :attached_sequence, :bigint
      add :deleted_at, :utc_datetime_usec
      add :deletion_state, :string, null: false, default: "active"
      add :deletion_requested_at, :utc_datetime_usec
      add :deletion_actor_id, :binary_id
      add :deletion_attempts, :integer, null: false, default: 0
      add :deletion_last_error, :string
      add :deletion_failed_at, :utc_datetime_usec

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:attachments, [:upload_session_id])
    create index(:attachments, [:message_id])
    create index(:attachments, [:room_id, :deleted_at])
    create index(:attachments, [:deletion_state, :deletion_requested_at])

    create constraint(:attachments, :attachments_size,
             check: "size_bytes > 0 AND size_bytes <= 26214400"
           )

    create constraint(:attachments, :attachments_checksum,
             check: "checksum_sha256 ~ '^[0-9a-f]{64}$'"
           )

    create constraint(:attachments, :attachments_deletion_state,
             check: "deletion_state IN ('active', 'deletion_pending', 'deleted')"
           )

    create constraint(:attachments, :attachments_deletion_attempts,
             check: "deletion_attempts >= 0"
           )

    create constraint(:attachments, :attachments_deletion_consistency,
             check:
               "(deletion_state = 'deleted' AND deleted_at IS NOT NULL) OR " <>
                 "(deletion_state IN ('active', 'deletion_pending') AND deleted_at IS NULL)"
           )
  end
end
