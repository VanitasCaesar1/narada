defmodule NaradaWeb.ChannelCase do
  use ExUnit.CaseTemplate

  using do
    quote do
      import Phoenix.ChannelTest
      import NaradaWeb.ChannelCase
      import NaradaWeb.SpecAssertions
      import Narada.Fixtures
      @endpoint NaradaWeb.Endpoint
    end
  end

  setup tags do
    Narada.DataCase.setup_sandbox(tags)
    :ok
  end

  def socket_params(user_id) do
    device = Narada.Fixtures.device_fixture(user_id, %{"platform" => "ios"})

    {ticket, _expires_at} = Narada.SocketTicket.issue(user_id, device.id)
    [connect_info: %{auth_token: ticket}]
  end

  @doc """
  The JSON form of a channel payload: atoms become strings, so an assertion reads what a client
  receives (`assert wire(reply)["code"] == "room_frozen"`).
  """
  def wire(payload), do: payload |> Jason.encode!() |> Jason.decode!()
end
