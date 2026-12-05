defmodule Narada.Chat.ClientOperation do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "client_operations" do
    field :actor_id, :binary_id
    field :operation_id, :binary_id
    field :operation_type, :string
    field :request_fingerprint, :string
    field :event_sequence, :integer
    field :result, :map, default: %{}

    belongs_to :room, Narada.Chat.Room
    belongs_to :message, Narada.Chat.Message

    timestamps(type: :utc_datetime_usec)
  end

  def changeset(operation, attrs) do
    operation
    |> cast(attrs, [
      :room_id,
      :actor_id,
      :operation_id,
      :operation_type,
      :request_fingerprint,
      :event_sequence,
      :message_id,
      :result
    ])
    |> validate_required([
      :room_id,
      :actor_id,
      :operation_id,
      :operation_type,
      :request_fingerprint,
      :event_sequence,
      :result
    ])
    |> validate_number(:event_sequence, greater_than: 0)
    |> validate_format(:request_fingerprint, ~r/\A[0-9a-f]{64}\z/)
    |> unique_constraint([:room_id, :actor_id, :operation_id],
      name: :client_operations_room_actor_operation_index
    )
    |> check_constraint(:event_sequence, name: :client_operations_event_sequence_positive)
    |> check_constraint(:request_fingerprint, name: :client_operations_fingerprint_sha256)
    |> foreign_key_constraint(:room_id)
    |> foreign_key_constraint(:message_id)
  end
end
