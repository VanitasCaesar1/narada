defmodule NaradaWeb.UserSocketTicketTest do
  use NaradaWeb.ChannelCase, async: true

  alias Narada.{Devices, SocketTicket, TestToken}
  alias NaradaWeb.UserSocket

  setup do
    user_id = Ecto.UUID.generate()
    other_user_id = Ecto.UUID.generate()

    device = device_fixture(user_id)

    second_device = device_fixture(user_id)

    other_device = device_fixture(other_user_id)

    %{
      user_id: user_id,
      other_user_id: other_user_id,
      device: device,
      second_device: second_device,
      other_device: other_device,
      installation_id: device.installation_id
    }
  end

  test "endpoint enables auth-token transport and filters socket credentials" do
    assert [{"/socket", UserSocket, options}] = NaradaWeb.Endpoint.__sockets__()
    assert options[:auth_token]
    assert options[:websocket]

    assert Phoenix.Logger.filter_values(%{
             "token" => "a-jwt",
             "ticket" => "a-ticket",
             "device_id" => "safe"
           }) == %{
             "token" => "[FILTERED]",
             "ticket" => "[FILTERED]",
             "device_id" => "safe"
           }
  end

  test "the socket speaks only the V2 serializer and caps frames and channels" do
    assert [{"/socket", UserSocket, options}] = NaradaWeb.Endpoint.__sockets__()
    websocket = options[:websocket]

    assert [{Phoenix.Socket.V2.JSONSerializer, "~> 2.0.0"}] = websocket[:serializer]
    assert websocket[:max_frame_size] == 262_144
    refute options[:longpoll]

    assert UserSocket.max_channels_per_transport() == 100
  end

  test "connects with a valid ticket and minimal claims", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.device.id)

    assert {:ok, socket} = connect(UserSocket, %{}, connect_info: %{auth_token: ticket})
    assert socket.assigns.user_id == context.user_id
    assert socket.assigns.device_id == context.device.id
  end

  test "rejects a ticket bound to another user's device", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.other_device.id)

    assert :error = connect(UserSocket, %{}, connect_info: %{auth_token: ticket})
  end

  test "rejects a ticket after its device is revoked", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.device.id)
    assert {:ok, _device} = Devices.revoke_current(context.user_id, context.installation_id)

    assert :error = connect(UserSocket, %{}, connect_info: %{auth_token: ticket})
  end

  test "rejects a tampered ticket", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.device.id)

    assert :error =
             connect(UserSocket, %{}, connect_info: %{auth_token: ticket <> "tampered"})
  end

  test "uses the ticket device binding instead of a device_id parameter", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.device.id)

    assert {:ok, socket} =
             connect(
               UserSocket,
               %{
                 "device_id" => context.second_device.id
               },
               connect_info: %{auth_token: ticket}
             )

    assert socket.assigns.device_id == context.device.id
  end

  test "refuses a JWT in socket params when the ticket is invalid", context do
    assert :error =
             connect(
               UserSocket,
               %{
                 "token" => TestToken.sign(context.user_id),
                 "device_id" => context.device.id
               },
               connect_info: %{auth_token: "invalid"}
             )
  end

  test "does not accept a ticket from socket query params", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.device.id)

    assert :error = connect(UserSocket, %{"ticket" => ticket})
  end

  test "refuses a token param without a ticket", context do
    token = TestToken.sign(context.user_id)

    assert :error =
             connect(
               UserSocket,
               %{"token" => token, "device_id" => context.device.id},
               connect_info: %{}
             )

    assert :error =
             connect(
               UserSocket,
               %{"token" => token, "device_id" => context.device.id},
               connect_info: %{auth_token: nil}
             )
  end

  test "rejects an otherwise valid ticket for a suspended user", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.device.id)
    assert {:ok, _user} = Narada.Accounts.suspend(context.user_id)

    assert :error = connect(UserSocket, %{}, connect_info: %{auth_token: ticket})
  end

  test "suspending a user disconnects a live socket", context do
    {ticket, _expires_at} = SocketTicket.issue(context.user_id, context.device.id)
    assert {:ok, socket} = connect(UserSocket, %{}, connect_info: %{auth_token: ticket})

    NaradaWeb.Endpoint.subscribe(UserSocket.id(socket))
    assert {:ok, _user} = Narada.Accounts.suspend(context.user_id)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "disconnect",
      payload: %{reason: "account_suspended"}
    }
  end
end
