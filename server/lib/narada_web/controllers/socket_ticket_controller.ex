defmodule NaradaWeb.SocketTicketController do
  use NaradaWeb, :controller

  alias Narada.{Devices, SocketTicket}

  action_fallback NaradaWeb.FallbackController

  def create(conn, %{"device_id" => device_id}) do
    user_id = conn.assigns.current_user_id

    if Devices.active?(device_id, user_id) do
      {ticket, expires_at} = SocketTicket.issue(user_id, device_id)

      conn
      |> put_resp_header("cache-control", "no-store")
      |> json(%{
        data: %{
          ticket: ticket,
          expires_at: Narada.Timestamp.encode(expires_at),
          device_id: device_id,
          socket_url: socket_url(),
          user_id: user_id,
          subject: conn.assigns.current_user.subject
        }
      })
    else
      {:error, :device_revoked}
    end
  end

  def create(_conn, _params), do: {:error, :invalid_device_id}

  # The socket address with a WebSocket scheme, built from the configured endpoint URL, never
  # from the request's Host header.
  defp socket_url do
    uri = URI.merge(NaradaWeb.Endpoint.url(), "/socket")
    to_string(%URI{uri | scheme: if(uri.scheme == "https", do: "wss", else: "ws")})
  end
end
