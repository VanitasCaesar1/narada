defmodule NaradaWeb.AttachmentControllerTest do
  @moduledoc """
  The upload flow over HTTP: allocate, complete, attach, download. Not async, because some
  tests unset the storage adapter.
  """
  use NaradaWeb.ConnCase, async: false

  alias Narada.{Attachments, Chat, TestToken}
  alias Narada.Storage.Memory

  setup %{conn: conn} do
    owner_id = Ecto.UUID.generate()
    room = direct_room_fixture(owner_id, Ecto.UUID.generate())

    conn = put_req_header(conn, "authorization", "Bearer #{TestToken.sign(owner_id)}")
    %{conn: conn, owner_id: owner_id, room: room}
  end

  test "allocate, upload, complete, attach and download", %{
    conn: conn,
    owner_id: owner_id,
    room: room
  } do
    body = :binary.copy("z", 2_048)
    attrs = file_attrs(body: body, filename: "récap.pdf")

    [allocation] =
      conn
      |> post(~p"/api/v1/rooms/#{room.id}/uploads", %{"files" => [attrs]})
      |> json_response(201)
      |> Map.fetch!("data")

    assert Map.keys(allocation) |> Enum.sort() == ["expires_at", "id", "upload"]

    assert %{"method" => "PUT", "url" => url, "headers" => headers, "expires_at" => _} =
             allocation["upload"]

    assert is_binary(url)
    assert headers["content-md5"] == Base.encode64(:crypto.hash(:md5, body))

    key = "attachments/#{room.id}/#{allocation["id"]}"
    :ok = Memory.put(key, body, headers["content-md5"])

    assert %{"data" => %{"id" => id, "state" => "verified"}} =
             conn |> post(~p"/api/v1/uploads/#{allocation["id"]}/complete") |> json_response(200)

    assert id == allocation["id"]

    assert %{"data" => %{"state" => "verified"}} =
             conn |> post(~p"/api/v1/uploads/#{allocation["id"]}/complete") |> json_response(200)

    {:ok, message} = Chat.send_message(room.id, owner_id, %{body: "file"})

    [attachment] =
      conn
      |> post(~p"/api/v1/messages/#{message.id}/attachments", %{
        "upload_session_ids" => [allocation["id"]],
        "operation_id" => Ecto.UUID.generate()
      })
      |> json_response(201)
      |> Map.fetch!("data")

    %{"data" => download} =
      conn |> get(~p"/api/v1/attachments/#{attachment["id"]}/download") |> json_response(200)

    assert Map.keys(download) |> Enum.sort() ==
             ["content_type", "expires_at", "filename", "size_bytes", "url"]

    query = download["url"] |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["response-content-type"] == "application/pdf"
    assert query["response-content-disposition"] =~ ~s(attachment; filename="r_cap.pdf")
    assert query["response-content-disposition"] =~ "filename*=UTF-8''r%C3%A9cap.pdf"
  end

  test "download is inline for an image and attachment for another type", %{
    conn: conn,
    owner_id: owner_id,
    room: room
  } do
    for {type, disposition} <- [{"image/png", "inline"}, {"application/pdf", "attachment"}] do
      allocation = verified_upload!(room.id, owner_id, content_type: type)
      {:ok, message} = Chat.send_message(room.id, owner_id, %{body: "file"})

      {:ok, [attachment]} =
        Attachments.attach(message.id, owner_id, [allocation.id], Ecto.UUID.generate())

      %{"data" => download} =
        conn |> get(~p"/api/v1/attachments/#{attachment.id}/download") |> json_response(200)

      query = download["url"] |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
      assert query["response-content-type"] == type
      assert String.starts_with?(query["response-content-disposition"], disposition <> ";")
    end
  end

  test "complete answers in the client shape", %{conn: conn, owner_id: owner_id, room: room} do
    {:ok, [allocation]} = Attachments.allocate(room.id, owner_id, [file_attrs()])
    path = ~p"/api/v1/uploads/#{allocation.id}/complete"

    assert %{"error" => %{"code" => 409, "message" => "upload_incomplete"}} =
             conn |> post(path) |> json_response(409)

    Memory.stub_head(allocation.storage_key, fn -> {:error, :timeout} end)

    assert %{"error" => %{"code" => 503, "message" => "storage_unavailable"}} =
             conn |> post(path) |> json_response(503)

    Memory.stub_head(allocation.storage_key, fn ->
      {:ok, %{size: 1, content_type: "application/pdf"}}
    end)

    assert %{"error" => %{"code" => 422, "message" => "verification_mismatch"}} =
             conn |> post(path) |> json_response(422)

    assert %{"error" => %{"code" => 409, "message" => "invalid_state"}} =
             conn |> post(path) |> json_response(409)

    assert %{"error" => %{"code" => 404, "message" => "not found"}} =
             conn
             |> post(~p"/api/v1/uploads/#{Ecto.UUID.generate()}/complete")
             |> json_response(404)

    assert build_conn() |> post(path) |> json_response(401)
  end

  test "another user's session is 404", %{owner_id: owner_id, room: room} do
    {:ok, [allocation]} = Attachments.allocate(room.id, owner_id, [file_attrs()])

    other =
      build_conn()
      |> put_req_header("authorization", "Bearer #{TestToken.sign(Ecto.UUID.generate())}")

    assert json_response(post(other, ~p"/api/v1/uploads/#{allocation.id}/complete"), 404)
  end

  test "a missing checksum is 422", %{conn: conn, room: room} do
    attrs = Map.delete(file_attrs(), "checksum_md5")

    assert %{"error" => %{"code" => 422}} =
             conn
             |> post(~p"/api/v1/rooms/#{room.id}/uploads", %{"files" => [attrs]})
             |> json_response(422)
  end

  test "allocate, complete and download are 503 without storage", %{
    conn: conn,
    owner_id: owner_id,
    room: room
  } do
    allocation = verified_upload!(room.id, owner_id)
    {:ok, message} = Chat.send_message(room.id, owner_id, %{body: "file"})

    {:ok, [attachment]} =
      Attachments.attach(message.id, owner_id, [allocation.id], Ecto.UUID.generate())

    previous = Application.get_env(:narada, Narada.Storage)
    Application.put_env(:narada, Narada.Storage, adapter: nil, prefix: "")
    on_exit(fn -> Application.put_env(:narada, Narada.Storage, previous) end)

    expected = %{"error" => %{"code" => 503, "message" => "storage_not_configured"}}

    assert expected ==
             conn
             |> post(~p"/api/v1/rooms/#{room.id}/uploads", %{"files" => [file_attrs()]})
             |> json_response(503)

    assert expected ==
             conn |> post(~p"/api/v1/uploads/#{allocation.id}/complete") |> json_response(503)

    assert expected ==
             conn |> get(~p"/api/v1/attachments/#{attachment.id}/download") |> json_response(503)
  end

  test "every reason the controller can emit has a status, and none is a 500" do
    reasons = [
      :not_found,
      :forbidden,
      :not_permitted,
      :expired,
      :send_blocked,
      :frozen,
      :managed,
      :too_old,
      :too_large,
      :unsupported_mime,
      :invalid_size,
      :invalid_checksum,
      :invalid_file_count,
      :invalid_upload_session,
      :too_many_attachments,
      :upload_incomplete,
      :storage_unavailable,
      :invalid_state,
      :verification_mismatch,
      :storage_not_configured,
      :invalid_state,
      :error,
      false
    ]

    expected = %{
      upload_incomplete: 409,
      invalid_state: 409,
      storage_unavailable: 503,
      storage_not_configured: 503,
      verification_mismatch: 422
    }

    for reason <- reasons do
      {status, message} = NaradaWeb.AttachmentController.error_status(reason)
      code = Plug.Conn.Status.code(status)
      assert code in 400..499 or code == 503, "#{inspect(reason)} gave #{code}"
      assert is_binary(message)
      if expected[reason], do: assert(code == expected[reason])
    end
  end
end
