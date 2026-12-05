defmodule NaradaWeb.ReportController do
  use NaradaWeb, :controller
  alias Narada.Reports

  def create(conn, %{"id" => message_id} = params) do
    user_id = conn.assigns.current_user_id

    case Reports.report_message(message_id, user_id, params["reason"]) do
      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: %{code: 404, message: "not found"}})

      {:ok, report} ->
        conn |> put_status(:created) |> json(%{data: report_json(report)})

      {:error, %Ecto.Changeset{}} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{error: %{code: 422, message: "invalid"}})
    end
  end

  defp report_json(report) do
    %{
      id: report.id,
      message_id: report.source_id,
      room_id: report.room_id,
      reporter_id: report.reporter_id,
      reported_user_id: report.reported_user_id,
      reason: report.reason,
      content_type: report.source_type,
      audit_metadata: report.audit_metadata,
      inserted_at: report.inserted_at
    }
  end
end
