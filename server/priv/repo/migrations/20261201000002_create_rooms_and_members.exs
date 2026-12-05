defmodule Narada.Repo.Migrations.CreateRoomsAndMembers do
  use Ecto.Migration

  def change do
    create table(:rooms, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :kind, :string, null: false
      add :external_key, :string, null: false
      add :name, :text
      add :frozen, :boolean, null: false, default: false
      add :send_until, :utc_datetime_usec
      add :last_message_at, :utc_datetime_usec
      add :last_message_preview, :text
      add :last_message_sender_id, :binary_id
      add :high_water_sequence, :bigint, null: false, default: 0
      add :event_floor_sequence, :bigint, null: false, default: 1

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:rooms, [:external_key])
    create index(:rooms, [:last_message_at])

    create constraint(:rooms, :rooms_kind_valid, check: "kind IN ('direct','group')")

    create constraint(:rooms, :rooms_high_water_sequence_nonnegative,
             check: "high_water_sequence >= 0"
           )

    create constraint(:rooms, :rooms_event_floor_sequence_positive,
             check: "event_floor_sequence >= 1"
           )

    create constraint(:rooms, :rooms_event_floor_within_high_water,
             check: "event_floor_sequence <= high_water_sequence + 1"
           )

    create table(:room_members, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :delete_all), null: false
      add :user_id, :binary_id, null: false
      add :role, :string, null: false, default: "member"
      add :display_name, :text
      add :avatar_url, :text
      add :unread_count, :integer, null: false, default: 0
      add :notifications_muted, :boolean, null: false, default: false
      add :send_blocked, :boolean, null: false, default: false
      add :hidden_at, :utc_datetime_usec
      add :archived_at, :utc_datetime_usec
      add :joined_sequence, :bigint, null: false, default: 0
      add :history_start_sequence, :bigint, null: false, default: 1
      add :last_read_sequence, :bigint, null: false, default: 0
      add :generation, :integer, null: false, default: 1
      add :left_sequence, :bigint

      timestamps(type: :utc_datetime_usec)
    end

    create index(:room_members, [:user_id])
    create index(:room_members, [:user_id, :hidden_at])
    create index(:room_members, [:user_id, :archived_at])
    create unique_index(:room_members, [:room_id, :user_id, :generation])

    create unique_index(:room_members, [:room_id, :user_id],
             where: "left_sequence IS NULL",
             name: :room_members_one_active_epoch_index
           )

    create constraint(:room_members, :room_members_role_valid,
             check: "role IN ('admin','member')"
           )

    create constraint(:room_members, :room_members_sequence_cursors_nonnegative,
             check:
               "joined_sequence >= 0 AND history_start_sequence >= 1 AND last_read_sequence >= 0"
           )

    create constraint(:room_members, :room_members_generation_positive, check: "generation >= 1")

    create constraint(:room_members, :room_members_epoch_order,
             check:
               "left_sequence IS NULL OR (left_sequence >= joined_sequence AND history_start_sequence <= left_sequence)"
           )
  end
end
