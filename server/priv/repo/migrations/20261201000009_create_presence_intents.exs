defmodule Narada.Repo.Migrations.CreatePresenceIntents do
  use Ecto.Migration

  def change do
    create table(:presence_intents, primary_key: false) do
      add :user_id, :binary_id, primary_key: true
      add :intent, :string, null: false
      add :version, :integer, null: false

      timestamps(type: :utc_datetime_usec)
    end

    create constraint(:presence_intents, :presence_intents_intent_check,
             check: "intent IN ('online', 'idle', 'dnd', 'offline')"
           )

    create constraint(:presence_intents, :presence_intents_version_check, check: "version > 0")
  end
end
