defmodule NaradaWeb.ReportController do
  use NaradaWeb, :controller
  alias Narada.Reports
  alias NaradaWeb.ReportJSON

  action_fallback NaradaWeb.FallbackController

  def create(conn, %{"message_id" => message_id} = params) do
    user_id = conn.assigns.current_user_id

    with {:ok, report} <- Reports.report_message(message_id, user_id, params["reason"]) do
      conn
      |> put_status(:created)
      |> put_view(json: ReportJSON)
      |> render(:show, report: report)
    end
  end
end
