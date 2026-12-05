defmodule Narada.Attachments.UploadSession do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id
  @states ~w(allocated verified attached abandoned)

  schema "upload_sessions" do
    field :user_id, :binary_id
    field :storage_key, :string
    field :filename, :string
    field :content_type, :string
    field :size_bytes, :integer
    field :checksum_sha256, :string
    field :checksum_md5, :string
    field :metadata, :map, default: %{}
    field :retention_policy, :string
    field :state, :string, default: "allocated"
    field :expires_at, :utc_datetime_usec
    field :verified_at, :utc_datetime_usec
    field :abandoned_at, :utc_datetime_usec
    belongs_to :room, Narada.Chat.Room
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(session, attrs) do
    session
    |> cast(attrs, [
      :room_id,
      :user_id,
      :storage_key,
      :filename,
      :content_type,
      :size_bytes,
      :checksum_sha256,
      :checksum_md5,
      :metadata,
      :retention_policy,
      :state,
      :expires_at,
      :verified_at,
      :abandoned_at
    ])
    |> validate_required([
      :room_id,
      :user_id,
      :storage_key,
      :filename,
      :content_type,
      :size_bytes,
      :checksum_sha256,
      :checksum_md5,
      :retention_policy,
      :state
    ])
    |> validate_inclusion(:state, @states)
    |> validate_number(:size_bytes, greater_than: 0, less_than_or_equal_to: 25 * 1024 * 1024)
    |> validate_format(:checksum_sha256, ~r/^[0-9a-f]{64}$/)
    |> validate_format(:checksum_md5, ~r/^[0-9a-f]{32}$/)
    |> unique_constraint(:storage_key)
    |> foreign_key_constraint(:room_id)
    |> check_constraint(:size_bytes, name: :upload_sessions_size)
    |> check_constraint(:checksum_sha256, name: :upload_sessions_checksum)
    |> check_constraint(:checksum_md5, name: :upload_sessions_checksum_md5)
  end
end
