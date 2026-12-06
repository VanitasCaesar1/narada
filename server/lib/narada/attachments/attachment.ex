defmodule Narada.Attachments.Attachment do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "attachments" do
    field :owner_id, :binary_id
    field :storage_key, :string
    field :filename, :string
    field :content_type, :string
    field :size_bytes, :integer
    field :checksum_sha256, :string
    field :metadata, :map, default: %{}
    field :retention_policy, :string
    field :attached_sequence, :integer
    field :position, :integer, default: 0
    field :deletion_state, :string, default: "active"
    field :deletion_requested_at, :utc_datetime_usec
    field :deletion_actor_id, :binary_id
    field :deletion_attempts, :integer, default: 0
    field :deletion_last_error, :string
    field :deletion_failed_at, :utc_datetime_usec
    field :deleted_at, :utc_datetime_usec
    belongs_to :upload_session, Narada.Attachments.UploadSession
    belongs_to :room, Narada.Chat.Room
    belongs_to :message, Narada.Chat.Message
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(attachment, attrs) do
    attachment
    |> cast(attrs, [
      :upload_session_id,
      :room_id,
      :message_id,
      :owner_id,
      :storage_key,
      :filename,
      :content_type,
      :size_bytes,
      :checksum_sha256,
      :metadata,
      :retention_policy,
      :attached_sequence,
      :position,
      :deletion_state,
      :deletion_requested_at,
      :deletion_actor_id,
      :deletion_attempts,
      :deletion_last_error,
      :deletion_failed_at,
      :deleted_at
    ])
    |> validate_required([
      :upload_session_id,
      :room_id,
      :owner_id,
      :storage_key,
      :filename,
      :content_type,
      :size_bytes,
      :checksum_sha256,
      :retention_policy
    ])
    |> validate_number(:size_bytes, greater_than: 0)
    |> validate_number(:position, greater_than_or_equal_to: 0, less_than: 32_768)
    |> validate_number(:deletion_attempts, greater_than_or_equal_to: 0)
    |> validate_inclusion(:deletion_state, ~w(active deletion_pending deleted))
    |> validate_format(:checksum_sha256, ~r/^[0-9a-f]{64}$/)
    |> unique_constraint(:upload_session_id)
    |> foreign_key_constraint(:upload_session_id)
    |> foreign_key_constraint(:room_id)
    |> foreign_key_constraint(:message_id)
    |> check_constraint(:size_bytes, name: :attachments_size)
    |> check_constraint(:checksum_sha256, name: :attachments_checksum)
    |> check_constraint(:deletion_state, name: :attachments_deletion_state)
    |> check_constraint(:deletion_attempts, name: :attachments_deletion_attempts)
    |> check_constraint(:deletion_state, name: :attachments_deletion_consistency)
  end
end
