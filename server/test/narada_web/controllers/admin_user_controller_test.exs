defmodule NaradaWeb.Admin.UserControllerTest do
  use NaradaWeb.ChannelCase, async: false

  import Plug.Conn
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2, post: 2, json_response: 2]

  alias Narada.{Accounts, Repo, SocketTicket, TestToken}
  alias Narada.Accounts.User
  alias NaradaWeb.UserSocket

  defp admin(), do: put_req_header(build_conn(), "authorization", "Bearer test-admin-key")

  defp user_count, do: Repo.aggregate(User, :count)

  test "suspend disconnects the user's sockets and blocks REST" do
    user_id = Ecto.UUID.generate()
    token = TestToken.sign(user_id)
    device = device_fixture(user_id)

    {ticket, _} = SocketTicket.issue(user_id, device.id)
    assert {:ok, socket} = connect(UserSocket, %{}, connect_info: %{auth_token: ticket})
    NaradaWeb.Endpoint.subscribe(UserSocket.id(socket))

    subject = subject_for(user_id)

    assert %{"data" => %{"user_id" => ^user_id, "subject" => ^subject, "status" => "suspended"}} =
             admin() |> post("/admin/v1/users/#{subject}/suspend") |> json_response(200)

    assert_receive %Phoenix.Socket.Broadcast{
      event: "disconnect",
      payload: %{reason: "account_suspended"}
    }

    assert %{"error" => %{"code" => "account_suspended", "status" => 403}} =
             build_conn()
             |> put_req_header("authorization", "Bearer #{token}")
             |> get("/api/v1/inbox")
             |> json_response(403)
  end

  test "suspend creates the user row for an unknown subject, with an encoded subject" do
    before = user_count()

    assert %{"data" => %{"subject" => "auth0|abc", "status" => "suspended", "user_id" => id}} =
             admin() |> post("/admin/v1/users/auth0%7Cabc/suspend") |> json_response(200)

    assert user_count() == before + 1
    assert %User{subject: "auth0|abc", status: "suspended"} = Accounts.get_user(id)
  end

  test "unsuspend restores access" do
    user_id = Ecto.UUID.generate()
    token = TestToken.sign(user_id)
    subject = subject_for(user_id)
    admin() |> post("/admin/v1/users/#{subject}/suspend") |> json_response(200)

    assert %{"data" => %{"status" => "active", "user_id" => ^user_id}} =
             admin() |> post("/admin/v1/users/#{subject}/unsuspend") |> json_response(200)

    assert %{"data" => _} =
             build_conn()
             |> put_req_header("authorization", "Bearer #{token}")
             |> get("/api/v1/inbox")
             |> json_response(200)
  end

  test "unsuspend for an unknown subject gives 404 user_not_found and creates no row" do
    before = user_count()

    assert %{"error" => %{"code" => "user_not_found"}} =
             admin() |> post("/admin/v1/users/nobody-here/unsuspend") |> json_response(404)

    assert user_count() == before
    assert {:error, :user_not_found} = Accounts.find_by_subject("nobody-here")
  end

  test "a subject over 255 bytes gives 422 validation_failed" do
    subject = String.duplicate("a", 256)

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"fields" => fields}}} =
             admin() |> post("/admin/v1/users/#{subject}/suspend") |> json_response(422)

    assert Enum.any?(fields, &(&1["field"] == "subject"))
  end

  test "without the admin key the route is refused" do
    assert %{"error" => %{"code" => "unauthorized"}} =
             build_conn() |> post("/admin/v1/users/x/suspend") |> json_response(401)
  end
end
