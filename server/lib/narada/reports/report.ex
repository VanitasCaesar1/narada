defmodule Narada.Reports.Report do
  use Ecto.Schema
  import Ecto.Changeset

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  schema "moderation_reports" do
    field :reporter_id, :binary_id
    field :reported_user_id, :binary_id
    field :source_type, :string
    field :source_id, :binary_id
    field :reason, :string
    field :audit_metadata, :map, default: %{}
    belongs_to :room, Narada.Chat.Room
    timestamps(type: :utc_datetime_usec, updated_at: false)
  end

  def changeset(report, attrs) do
    report
    |> cast(attrs, [
      :room_id,
      :reporter_id,
      :reported_user_id,
      :source_type,
      :source_id,
      :reason,
      :audit_metadata
    ])
    |> validate_required([:room_id, :reporter_id, :source_type, :source_id, :reason])
    |> validate_inclusion(:source_type, ~w(message))
    |> validate_length(:reason, min: 1, max: 100)
    |> unique_constraint([:reporter_id, :source_type, :source_id])
    |> foreign_key_constraint(:room_id)
  end
end
