defmodule NaradaWeb.SocketTicketControllerTest do
  use NaradaWeb.ConnCase, async: true

  alias Narada.{Devices, SocketTicket, TestToken}

  setup %{conn: conn} do
    user_id = Ecto.UUID.generate()
    other_user_id = Ecto.UUID.generate()

    device = device_fixture(user_id)

    other_device = device_fixture(other_user_id)

    conn = put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")

    %{
      conn: conn,
      user_id: user_id,
      other_user_id: other_user_id,
      device: device,
      other_device: other_device,
      installation_id: device.installation_id
    }
  end

  test "issues a no-store ticket bound to an active owned device", context do
    before = DateTime.utc_now(:second)

    conn =
      context.conn
      |> Map.put(:host, "attacker.example")
      |> post("/api/v1/socket-ticket", %{"device_id" => context.device.id})

    assert get_resp_header(conn, "cache-control") == ["no-store"]

    assert %{
             "data" => %{
               "ticket" => ticket,
               "expires_at" => expires_at,
               "device_id" => device_id,
               "socket_url" => socket_url,
               "user_id" => user_id,
               "subject" => subject
             }
           } = json_response(conn, 200)

    # The URL comes from the configured public URL (the endpoint `url`, which
    # NARADA_PUBLIC_URL drives in prod), never from the request host.
    assert device_id == context.device.id
    assert user_id == context.user_id
    assert subject == context.user_id
    assert socket_url == "https://chat.narada.test/socket"
    refute socket_url =~ "attacker.example"
    assert {:ok, claims} = SocketTicket.verify(ticket)
    assert claims == %{"user_id" => context.user_id, "device_id" => device_id}

    assert {:ok, expires_at, 0} = DateTime.from_iso8601(expires_at)
    assert DateTime.diff(expires_at, before, :second) in 60..61
  end

  test "does not issue for another user's device", context do
    conn = post(context.conn, "/api/v1/socket-ticket", %{"device_id" => context.other_device.id})

    assert json_response(conn, 403) == %{
             "error" => %{"code" => 403, "message" => "forbidden"}
           }
  end

  test "does not issue for a revoked device", context do
    assert {:ok, _device} = Devices.revoke_current(context.user_id, context.installation_id)

    conn = post(context.conn, "/api/v1/socket-ticket", %{"device_id" => context.device.id})

    assert json_response(conn, 403) == %{
             "error" => %{"code" => 403, "message" => "forbidden"}
           }
  end

  test "does not issue for a suspended user", context do
    {:ok, _} = Narada.Accounts.suspend(context.user_id)

    conn = post(context.conn, "/api/v1/socket-ticket", %{"device_id" => context.device.id})

    assert json_response(conn, 403) == %{
             "error" => %{"code" => 403, "message" => "account_suspended"}
           }
  end
end
