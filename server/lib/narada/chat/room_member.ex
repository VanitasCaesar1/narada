defmodule Narada.Chat.RoomMember do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "room_members" do
    field :user_id, :binary_id
    field :subject, :string
    field :role, :string, default: "member"
    field :display_name, :string
    field :avatar_url, :string
    field :unread_count, :integer, default: 0
    field :send_blocked, :boolean, default: false
    field :notifications_muted, :boolean, default: false
    field :hidden_at, :utc_datetime_usec
    field :archived_at, :utc_datetime_usec
    field :joined_sequence, :integer, default: 0
    field :history_start_sequence, :integer, default: 1
    field :left_sequence, :integer
    field :generation, :integer, default: 1
    field :last_read_sequence, :integer, default: 0

    belongs_to :room, Narada.Chat.Room

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(member, attrs) do
    member
    |> cast(attrs, [
      :room_id,
      :user_id,
      :subject,
      :role,
      :display_name,
      :avatar_url,
      :unread_count,
      :send_blocked,
      :notifications_muted,
      :hidden_at,
      :archived_at,
      :joined_sequence,
      :history_start_sequence,
      :left_sequence,
      :generation,
      :last_read_sequence
    ])
    |> validate_required([:room_id, :user_id, :subject])
    |> check_constraint(:role, name: :room_members_role_valid)
    |> validate_number(:joined_sequence, greater_than_or_equal_to: 0)
    |> validate_number(:history_start_sequence, greater_than_or_equal_to: 1)
    |> validate_number(:left_sequence, greater_than_or_equal_to: 0)
    |> validate_number(:generation, greater_than: 0)
    |> validate_number(:last_read_sequence, greater_than_or_equal_to: 0)
    |> unique_constraint([:room_id, :user_id, :generation])
    |> unique_constraint([:room_id, :user_id], name: :room_members_one_active_epoch_index)
    |> check_constraint(:generation, name: :room_members_generation_positive)
    |> check_constraint(:left_sequence, name: :room_members_epoch_order)
  end
end
