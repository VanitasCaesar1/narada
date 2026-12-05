defmodule Narada.Chat.Room do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @kinds ~w(direct group)

  schema "rooms" do
    field :kind, :string
    field :send_until, :utc_datetime_usec
    field :external_key, :string
    field :name, :string
    field :frozen, :boolean, default: false
    field :last_message_at, :utc_datetime_usec
    field :last_message_preview, :string
    field :last_message_sender_id, :binary_id
    field :high_water_sequence, :integer, default: 0
    field :event_floor_sequence, :integer, default: 1

    has_many :members, Narada.Chat.RoomMember, where: [left_sequence: nil]
    has_many :membership_epochs, Narada.Chat.RoomMember
    has_many :messages, Narada.Chat.Message
    has_many :events, Narada.Chat.RoomEvent

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(room, attrs) do
    room
    |> cast(attrs, [
      :kind,
      :external_key,
      :name,
      :frozen,
      :send_until,
      :last_message_at,
      :last_message_preview,
      :last_message_sender_id,
      :high_water_sequence,
      :event_floor_sequence
    ])
    |> validate_required([:kind, :external_key])
    |> validate_inclusion(:kind, @kinds)
    |> validate_length(:name, max: 255)
    |> validate_number(:high_water_sequence, greater_than_or_equal_to: 0)
    |> validate_number(:event_floor_sequence, greater_than_or_equal_to: 1)
    |> check_constraint(:event_floor_sequence, name: :rooms_event_floor_within_high_water)
    |> check_constraint(:kind, name: :rooms_kind_valid)
    |> unique_constraint(:external_key)
  end
end
