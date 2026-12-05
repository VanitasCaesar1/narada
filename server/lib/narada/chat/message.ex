defmodule Narada.Chat.Message do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @types ~w(text system custom attachment image file audio)

  schema "messages" do
    field :sender_id, :binary_id
    field :body, :string
    field :type, :string, default: "text"
    field :custom, :map, default: %{}
    field :silent, :boolean, default: false
    field :client_message_id, :binary_id
    field :edited_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
    field :sequence, :integer
    field :revision, :integer, default: 1
    field :last_event_sequence, :integer
    field :request_fingerprint, :string

    belongs_to :room, Narada.Chat.Room
    belongs_to :reply_to, __MODULE__
    has_many :reactions, Narada.Chat.Reaction
    has_many :receipts, Narada.Chat.Receipt

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(message, attrs) do
    message
    |> cast(attrs, [
      :room_id,
      :sender_id,
      :body,
      :type,
      :custom,
      :silent,
      :client_message_id,
      :reply_to_id,
      :edited_at,
      :deleted_at,
      :sequence,
      :revision,
      :last_event_sequence,
      :request_fingerprint
    ])
    |> validate_required([:room_id, :type])
    |> validate_inclusion(:type, @types)
    |> validate_length(:body, max: 10_000)
    |> validate_number(:sequence, greater_than: 0)
    |> validate_number(:revision, greater_than: 0)
    |> validate_number(:last_event_sequence, greater_than: 0)
    |> validate_format(:request_fingerprint, ~r/\A[0-9a-f]{64}\z/)
    |> unique_constraint([:room_id, :sequence], name: :messages_room_sequence_index)
    |> unique_constraint([:room_id, :sender_id, :client_message_id],
      name: :messages_room_sender_client_message_id_index
    )
    |> check_constraint(:sequence, name: :messages_ledger_fields_complete)
    |> foreign_key_constraint(:reply_to_id, name: :messages_reply_to_same_room_fkey)
  end

  def managed_changeset(message, attrs), do: changeset(message, attrs)
end
