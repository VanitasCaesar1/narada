defmodule Narada.Repo.Migrations.AddPositionToAttachments do
  use Ecto.Migration

  def change do
    alter table(:attachments) do
      add :position, :smallint, null: false, default: 0
    end
  end
end
