defmodule NaradaWeb.SocketTicketController do
  use NaradaWeb, :controller

  alias Narada.{Devices, SocketTicket}

  def create(conn, %{"device_id" => device_id}) do
    user_id = conn.assigns.current_user_id

    if Devices.active?(device_id, user_id) do
      {ticket, expires_at} = SocketTicket.issue(user_id, device_id)

      conn
      |> put_resp_header("cache-control", "no-store")
      |> json(%{
        data: %{
          ticket: ticket,
          expires_at: expires_at,
          device_id: device_id,
          socket_url: URI.merge(NaradaWeb.Endpoint.url(), "/socket") |> to_string(),
          user_id: user_id,
          subject: conn.assigns.current_user.subject
        }
      })
    else
      forbidden(conn)
    end
  end

  def create(conn, _params), do: forbidden(conn)

  defp forbidden(conn) do
    conn
    |> put_status(:forbidden)
    |> json(%{error: %{code: 403, message: "forbidden"}})
  end
end
