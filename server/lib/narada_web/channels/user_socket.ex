defmodule NaradaWeb.UserSocket do
  # Clients join the rooms on screen only; `inbox:` covers the rest.
  @max_channels_per_transport Narada.Limits.socket_max_channels()

  use Phoenix.Socket, max_channels_per_transport: @max_channels_per_transport

  alias Narada.{Devices, SocketTicket}

  channel "room:*", NaradaWeb.RoomChannel
  channel "inbox:*", NaradaWeb.InboxChannel
  channel "presence:*", NaradaWeb.PresenceChannel

  @doc "The most channels one socket may join; Phoenix refuses a join beyond it."
  @spec max_channels_per_transport() :: pos_integer()
  def max_channels_per_transport, do: @max_channels_per_transport

  @impl true
  def connect(_params, socket, %{auth_token: ticket}) when is_binary(ticket) and ticket != "" do
    with {:ok, claims} <- SocketTicket.verify(ticket) do
      connect_device(socket, claims["user_id"], claims["device_id"])
    else
      _ -> :error
    end
  end

  def connect(_params, _socket, %{auth_token: token}) when not is_nil(token), do: :error

  def connect(_params, _socket, _connect_info), do: :error

  defoverridable handle_in: 2

  # A frame the serializer could not parse closes the socket with 1007; see
  # `NaradaWeb.SocketSerializer`. Every other frame goes to Phoenix, already decoded.
  @impl true
  def handle_in({payload, opts}, state) do
    message = NaradaWeb.SocketSerializer.decode!(payload, opts)

    if NaradaWeb.SocketSerializer.invalid_frame?(message),
      do: {:stop, :normal, NaradaWeb.SocketSerializer.close_code(), state},
      else: super({message, [opcode: :decoded]}, state)
  end

  @impl true
  def id(socket), do: "device_socket:#{socket.assigns.device_id}"

  defp connect_device(socket, user_id, device_id) do
    with false <- Narada.Accounts.suspended?(user_id),
         true <- Devices.active?(device_id, user_id) do
      {:ok,
       socket
       |> assign(:user_id, user_id)
       |> assign(:device_id, device_id)}
    else
      _ -> :error
    end
  end
end
