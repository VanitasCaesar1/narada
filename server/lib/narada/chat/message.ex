defmodule Narada.Chat.Message do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @types ~w(text system custom attachment image file audio)
  @body_max Narada.Limits.message_body_max()
  @custom_max_bytes Narada.Limits.message_custom_max_bytes()

  @doc "The longest `body`, in Unicode code points."
  @spec body_max() :: pos_integer()
  def body_max, do: @body_max

  @doc "The largest `custom`, as its compact JSON encoding in bytes."
  @spec custom_max_bytes() :: pos_integer()
  def custom_max_bytes, do: @custom_max_bytes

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

    has_many :attachments, Narada.Attachments.Attachment,
      where: [deletion_state: "active"],
      preload_order: [asc: :position, asc: :inserted_at]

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
    |> validate_length(:body, max: @body_max, count: :codepoints)
    |> validate_custom_size()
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

  defp validate_custom_size(changeset) do
    validate_change(changeset, :custom, fn :custom, custom ->
      if byte_size(Jason.encode!(custom)) > @custom_max_bytes,
        do: [
          custom:
            {"should be at most %{count} byte(s)",
             validation: :length, kind: :max, count: @custom_max_bytes, type: :map}
        ],
        else: []
    end)
  end
end
