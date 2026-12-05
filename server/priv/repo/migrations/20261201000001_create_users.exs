defmodule Narada.Repo.Migrations.CreateUsers do
  use Ecto.Migration

  @system_user_id "00000000-0000-0000-0000-000000000001"

  def up do
    create table(:users, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :issuer, :text, null: false
      add :subject, :text, null: false
      add :display_name, :text
      add :avatar_url, :text
      add :status, :text, null: false, default: "active"

      timestamps(type: :utc_datetime_usec)
    end

    create unique_index(:users, [:issuer, :subject])

    create constraint(:users, :users_status_valid, check: "status IN ('active','suspended')")

    # The reserved system user: sender and ledger actor of server messages. No
    # token can carry the issuer `narada:system`, so no client can sign in as it.
    execute """
            INSERT INTO users (id, issuer, subject, display_name, status, inserted_at, updated_at)
            VALUES ('#{@system_user_id}', 'narada:system', 'system', 'System', 'active', now(), now())
            """,
            ""
  end

  def down do
    drop table(:users)
  end
end
