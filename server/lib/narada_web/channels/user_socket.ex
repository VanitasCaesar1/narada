defmodule NaradaWeb.UserSocket do
  use Phoenix.Socket

  alias Narada.{Devices, SocketTicket}

  channel "room:*", NaradaWeb.RoomChannel
  channel "inbox:*", NaradaWeb.InboxChannel
  channel "presence:*", NaradaWeb.PresenceChannel

  @impl true
  def connect(_params, socket, %{auth_token: ticket}) when is_binary(ticket) and ticket != "" do
    with {:ok, claims} <- SocketTicket.verify(ticket) do
      connect_device(socket, claims["user_id"], claims["device_id"], claims)
    else
      _ -> :error
    end
  end

  def connect(_params, _socket, %{auth_token: token}) when not is_nil(token), do: :error

  def connect(_params, _socket, _connect_info), do: :error

  @impl true
  def id(socket), do: "device_socket:#{socket.assigns.device_id}"

  defp connect_device(socket, user_id, device_id, claims) do
    with false <- Narada.Accounts.suspended?(user_id),
         true <- Devices.active?(device_id, user_id) do
      {:ok,
       socket
       |> assign(:user_id, user_id)
       |> assign(:device_id, device_id)
       |> assign(:claims, claims)}
    else
      _ -> :error
    end
  end
end
