defmodule Narada.Repo.Migrations.CreateModerationReports do
  use Ecto.Migration

  def up do
    create table(:moderation_reports, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :room_id, references(:rooms, type: :binary_id, on_delete: :nothing), null: false
      add :reporter_id, :binary_id, null: false
      add :reported_user_id, :binary_id
      add :source_type, :string, null: false
      add :source_id, :binary_id, null: false
      add :reason, :string, null: false
      add :audit_metadata, :map, null: false, default: %{}

      timestamps(type: :utc_datetime_usec, updated_at: false)
    end

    create unique_index(:moderation_reports, [:reporter_id, :source_type, :source_id])
    create index(:moderation_reports, [:room_id, :inserted_at])

    execute("""
    CREATE FUNCTION prevent_moderation_report_mutation() RETURNS trigger AS $$
    BEGIN
      RAISE EXCEPTION 'moderation reports are immutable';
    END;
    $$ LANGUAGE plpgsql;
    """)

    execute("""
    CREATE TRIGGER moderation_reports_immutable
    BEFORE UPDATE OR DELETE ON moderation_reports
    FOR EACH ROW EXECUTE FUNCTION prevent_moderation_report_mutation();
    """)
  end

  def down do
    execute("DROP TRIGGER IF EXISTS moderation_reports_immutable ON moderation_reports")
    execute("DROP FUNCTION IF EXISTS prevent_moderation_report_mutation()")
    drop table(:moderation_reports)
  end
end
