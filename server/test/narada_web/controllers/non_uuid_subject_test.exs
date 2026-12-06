defmodule NaradaWeb.NonUuidSubjectTest do
  use NaradaWeb.ChannelCase, async: false
  import Plug.Conn
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 3, put: 3, json_response: 2]

  alias Narada.TestToken
  alias NaradaWeb.UserSocket

  test "a subject that is not a UUID works end to end: REST, ticket, socket and inbox" do
    subject = "auth0|abc"
    token = TestToken.sign(subject)

    authed = fn -> put_req_header(build_conn(), "authorization", "Bearer #{token}") end

    assert %{"data" => _} = authed.() |> get("/api/v1/inbox") |> json_response(200)

    %{"data" => %{"id" => device}} =
      authed.()
      |> put("/api/v1/devices/current", %{
        "installation_id" => Ecto.UUID.generate(),
        "platform" => "web"
      })
      |> json_response(200)

    %{"data" => %{"ticket" => ticket, "user_id" => user_id, "subject" => ^subject}} =
      authed.()
      |> post("/api/v1/socket-ticket", %{"device_id" => device})
      |> json_response(200)

    assert {:ok, _} = Ecto.UUID.cast(user_id)
    assert user_id != subject

    assert {:ok, socket} = connect(UserSocket, %{}, connect_info: %{auth_token: ticket})
    assert socket.assigns.user_id == user_id
    assert {:ok, _, _} = subscribe_and_join(socket, "inbox:#{user_id}", %{})
  end
end
