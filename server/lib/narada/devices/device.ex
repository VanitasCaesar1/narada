defmodule Narada.Devices.Device do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}

  # `platform` is a short lowercase label describing the client. Suggested
  # values are ios, android, web, macos, windows and linux, but any token
  # matching @platform_format is accepted. Nothing in the server branches on it.
  @platform_format ~r/\A[a-z0-9_-]{1,32}\z/

  schema "registered_devices" do
    field :user_id, :binary_id
    field :installation_id, :string
    field :platform, :string
    field :push_token, :string
    field :metadata, :map, default: %{}
    field :delivered_room_sequences, :map, default: %{}
    field :revoked_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
    timestamps(type: :utc_datetime_usec)
  end

  def changeset(device, attrs) do
    device
    |> cast(attrs, [
      :user_id,
      :installation_id,
      :platform,
      :push_token,
      :metadata,
      :delivered_room_sequences,
      :revoked_at,
      :last_seen_at
    ])
    |> validate_required([:user_id, :installation_id, :platform])
    |> validate_format(:platform, @platform_format)
    |> validate_length(:installation_id, min: 1, max: 255)
    |> unique_constraint([:user_id, :installation_id])
  end
end
