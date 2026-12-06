defmodule NaradaWeb.AttachmentControllerTest do
  @moduledoc """
  The upload flow over HTTP: allocate, complete, attach, download. Not async, because some
  tests unset the storage adapter.
  """
  use NaradaWeb.ConnCase, async: false
  alias Narada.Chat.MessageParams.Send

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
    assert_wire_timestamps(allocation)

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

    {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "file"})

    [attachment] =
      conn
      |> post(~p"/api/v1/messages/#{message.id}/attachments", %{
        "upload_session_ids" => [allocation["id"]],
        "operation_id" => Ecto.UUID.generate()
      })
      |> json_response(201)
      |> Map.fetch!("data")

    assert_schema(attachment, "Attachment")

    %{"data" => download} =
      conn |> get(~p"/api/v1/attachments/#{attachment["id"]}/download") |> json_response(200)

    assert_wire_timestamps(download)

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
      {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "file"})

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

    assert %{"error" => %{"code" => "upload_incomplete", "status" => 409}} =
             conn |> post(path) |> json_response(409)

    Memory.stub_head(allocation.storage_key, fn -> {:error, :timeout} end)

    assert %{"error" => %{"code" => "storage_unavailable", "status" => 503}} =
             conn |> post(path) |> json_response(503)

    Memory.stub_head(allocation.storage_key, fn ->
      {:ok, %{size: 1, content_type: "application/pdf"}}
    end)

    assert %{"error" => %{"code" => "verification_mismatch", "status" => 422}} =
             conn |> post(path) |> json_response(422)

    assert %{"error" => %{"code" => "upload_invalid_state", "status" => 409}} =
             conn |> post(path) |> json_response(409)

    assert %{"error" => %{"code" => "upload_not_found", "status" => 404}} =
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

    assert %{"error" => %{"code" => "invalid_checksum", "status" => 422}} =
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
    {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "file"})

    {:ok, [attachment]} =
      Attachments.attach(message.id, owner_id, [allocation.id], Ecto.UUID.generate())

    previous = Application.get_env(:narada, Narada.Storage)
    Application.put_env(:narada, Narada.Storage, adapter: nil, prefix: "")
    on_exit(fn -> Application.put_env(:narada, Narada.Storage, previous) end)

    expected = %{
      "error" => %{
        "code" => "storage_not_configured",
        "message" => "File storage is not configured.",
        "status" => 503,
        "details" => %{}
      }
    }

    assert expected ==
             conn
             |> post(~p"/api/v1/rooms/#{room.id}/uploads", %{"files" => [file_attrs()]})
             |> json_response(503)

    assert expected ==
             conn |> post(~p"/api/v1/uploads/#{allocation.id}/complete") |> json_response(503)

    assert expected ==
             conn |> get(~p"/api/v1/attachments/#{attachment.id}/download") |> json_response(503)
  end

  test "every reason the attachment path returns maps to a client code, never internal" do
    reasons = [
      :room_not_found,
      :message_not_found,
      :upload_not_found,
      :attachment_not_found,
      :not_member,
      :not_permitted,
      :send_window_closed,
      :send_blocked,
      :room_frozen,
      :message_deleted,
      :system_message,
      {:file_too_large, 1},
      :file_type_not_allowed,
      :invalid_size,
      :invalid_checksum,
      :invalid_file_count,
      :invalid_upload_ids,
      :invalid_operation_id,
      :too_many_attachments,
      :upload_incomplete,
      :upload_invalid_state,
      :verification_mismatch,
      :storage_unavailable,
      :storage_not_configured
    ]

    for reason <- reasons do
      assert {code, _details} = NaradaWeb.ErrorCodes.from_reason(reason)
      assert code != :internal, inspect(reason)
    end
  end

  test "a lowered size cap is file_too_large with details.max_bytes", %{conn: conn, room: room} do
    Narada.TestEnv.put(:uploads, max_bytes: 512)

    body =
      conn
      |> post(~p"/api/v1/rooms/#{room.id}/uploads", %{"files" => [file_attrs()]})
      |> json_response(422)

    assert %{"error" => %{"code" => "file_too_large", "status" => 422} = error} = body
    assert error["details"] == %{"max_bytes" => 512}
  end

  test "a type outside a custom list is file_type_not_allowed", %{conn: conn, room: room} do
    Narada.TestEnv.put(:uploads, allowed_types: ["image/png"])

    assert %{"error" => %{"code" => "file_type_not_allowed"}} =
             conn
             |> post(~p"/api/v1/rooms/#{room.id}/uploads", %{"files" => [file_attrs()]})
             |> json_response(422)
  end

  test "an SVG upload is accepted when any type is allowed, and downloads as an attachment", %{
    conn: conn,
    owner_id: owner_id,
    room: room
  } do
    Narada.TestEnv.put(:uploads, allowed_types: ["*"])
    allocation = verified_upload!(room.id, owner_id, content_type: "image/svg+xml")
    {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "svg"})

    {:ok, [attachment]} =
      Attachments.attach(message.id, owner_id, [allocation.id], Ecto.UUID.generate())

    %{"data" => download} =
      conn |> get(~p"/api/v1/attachments/#{attachment.id}/download") |> json_response(200)

    query = download["url"] |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["response-content-disposition"] =~ "attachment; "
  end
end
