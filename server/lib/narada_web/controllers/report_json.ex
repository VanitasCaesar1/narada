defmodule NaradaWeb.ReportJSON do
  @moduledoc "The `report` shape. Moderator fields (`content_type`, `audit_metadata`) are not part of it."

  alias Narada.Reports.Report
  alias Narada.Timestamp

  @type t :: %{
          id: String.t(),
          message_id: String.t(),
          room_id: String.t(),
          reporter_id: String.t(),
          reported_user_id: String.t(),
          reason: String.t(),
          created_at: String.t()
        }

  @spec report(%Report{}) :: t()
  def report(%Report{} = report) do
    %{
      id: report.id,
      message_id: report.source_id,
      room_id: report.room_id,
      reporter_id: report.reporter_id,
      reported_user_id: report.reported_user_id,
      reason: report.reason,
      created_at: Timestamp.encode(report.inserted_at)
    }
  end

  # `render/3` entry point.
  def show(%{report: report}), do: %{data: report(report)}
end
