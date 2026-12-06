defmodule NaradaWeb.NulPathParamsTest do
  @moduledoc """
  A NUL character (`%00`) in a value taken from the URL path is refused with the route's usual
  client error. PostgreSQL cannot store one, so it must not reach a query.
  """
  use NaradaWeb.ConnCase, async: false

  alias Narada.TestToken

  @nul "a%00b"
  @uuid "00000000-0000-4000-8000-000000000000"

  defp user_conn(conn, user_id),
    do: put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")

  defp admin_conn(conn), do: put_req_header(conn, "authorization", "Bearer test-admin-key")

  defp code(conn), do: conn.resp_body |> Jason.decode!() |> get_in(["error", "code"])

  describe "admin routes" do
    setup %{conn: conn} do
      room = group_room_fixture(Ecto.UUID.generate(), [Ecto.UUID.generate()])
      {:ok, conn: admin_conn(conn), room: room}
    end

    test "a subject with a NUL is not found or invalid, never a 500", %{conn: conn, room: room} do
      assert conn |> post("/admin/v1/users/#{@nul}/suspend") |> code() == "validation_failed"
      assert conn |> post("/admin/v1/users/#{@nul}/unsuspend") |> code() == "user_not_found"

      assert conn |> delete("/admin/v1/rooms/#{room.id}/members/#{@nul}") |> code() ==
               "user_not_found"

      assert conn |> put("/admin/v1/rooms/#{room.id}/members/#{@nul}", %{}) |> code() ==
               "validation_failed"
    end

    test "a NUL in a member subject of the room body is refused", %{conn: conn} do
      body = %{"members" => [%{"subject" => "a\u0000b"}]}
      assert conn |> put("/admin/v1/rooms/by-key/k1", body) |> code() == "validation_failed"
    end

    test "a NUL in the room key or the room id is refused", %{conn: conn} do
      assert conn |> put("/admin/v1/rooms/by-key/#{@nul}", %{}) |> code() == "validation_failed"
      assert conn |> put("/admin/v1/rooms/#{@nul}/members/x", %{}) |> code() == "room_not_found"
      assert conn |> delete("/admin/v1/rooms/#{@nul}/members/x") |> code() == "room_not_found"
      assert conn |> post("/admin/v1/rooms/#{@nul}/messages", %{}) |> code() == "room_not_found"
    end
  end

  describe "client routes" do
    setup %{conn: conn} do
      user_id = Ecto.UUID.generate()
      room = group_room_fixture(user_id, [Ecto.UUID.generate()])
      {:ok, conn: user_conn(conn, user_id), room: room}
    end

    test "a NUL in any path value never gives a 500", %{conn: conn, room: room} do
      paths = [
        get: "/api/v1/rooms/#{@nul}",
        patch: "/api/v1/rooms/#{@nul}/me",
        post: "/api/v1/rooms/#{@nul}/hide",
        post: "/api/v1/rooms/#{@nul}/read",
        delete: "/api/v1/rooms/#{room.id}/members/#{@nul}",
        delete: "/api/v1/rooms/#{@nul}/members/#{@uuid}",
        post: "/api/v1/rooms/#{@nul}/messages",
        get: "/api/v1/rooms/#{@nul}/history",
        get: "/api/v1/rooms/#{@nul}/events",
        get: "/api/v1/rooms/#{@nul}/search",
        patch: "/api/v1/rooms/#{room.id}/messages/#{@nul}",
        delete: "/api/v1/rooms/#{room.id}/messages/#{@nul}",
        post: "/api/v1/rooms/#{room.id}/messages/#{@nul}/hide",
        put: "/api/v1/rooms/#{room.id}/messages/#{@nul}/reaction",
        post: "/api/v1/messages/#{@nul}/reports",
        post: "/api/v1/rooms/#{@nul}/uploads",
        post: "/api/v1/uploads/#{@nul}/complete",
        post: "/api/v1/messages/#{@nul}/attachments",
        get: "/api/v1/attachments/#{@nul}/download",
        delete: "/api/v1/attachments/#{@nul}"
      ]

      for {method, path} <- paths do
        resp = Phoenix.ConnTest.dispatch(conn, @endpoint, method, path, %{})
        assert resp.status in 400..499, "#{method} #{path}: #{resp.status}"
        refute code(resp) == "internal", "#{method} #{path}"
      end
    end
  end
end
