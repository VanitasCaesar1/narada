defmodule Narada.AttachmentsTest do
  use Narada.DataCase, async: false
  alias Narada.Chat.MessageParams.Send
  use Oban.Testing, repo: Narada.Repo

  import Ecto.Query

  alias Narada.{Attachments, Chat, Repo}
  alias Narada.Attachments.{DeletionWorker, UploadSession}
  alias Narada.Chat.{Message, RoomEvent}
  alias Narada.Storage.{DeleteObjectWorker, Memory}
  alias NaradaWeb.RoomEventJSON

  test "allocates, uploads, completes, attaches, and authorizes a download URL" do
    sender_id = Ecto.UUID.generate()
    recipient_id = Ecto.UUID.generate()

    room = direct_room_fixture(sender_id, recipient_id)
    body = :binary.copy("a", 1_024)
    attrs = file_attrs(body: body)

    assert {:ok, [allocation]} = Attachments.allocate(room.id, sender_id, [attrs])

    assert allocation.retention_policy == "permanent"
    assert allocation.storage_key == "attachments/#{room.id}/#{allocation.id}"
    assert allocation.upload.method == "PUT"
    assert allocation.upload.url =~ allocation.storage_key
    assert %DateTime{} = allocation.upload.expires_at
    assert allocation.upload.headers["content-md5"] == Base.encode64(:crypto.hash(:md5, body))
    assert allocation.upload.headers["content-type"] == "application/pdf"

    session = Repo.get!(UploadSession, allocation.id)
    assert session.checksum_sha256 == attrs["checksum_sha256"]
    assert session.checksum_md5 == attrs["checksum_md5"]

    :ok = Memory.put(allocation.storage_key, body, allocation.upload.headers["content-md5"])

    assert {:ok, %UploadSession{state: "verified"}} =
             Attachments.complete(allocation.id, sender_id)

    {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "attachment follows"})

    assert {:ok, [attachment]} =
             Attachments.attach(message.id, sender_id, [allocation.id], Ecto.UUID.generate())

    assert attachment.checksum_sha256 == attrs["checksum_sha256"]
    persisted_message = Narada.Repo.get!(Narada.Chat.Message, message.id)
    refute Map.has_key?(persisted_message.custom, "attachment_id")
    assert persisted_message.custom["attachment_ids"] == [attachment.id]

    assert {:ok, download} = Attachments.authorize_download(attachment.id, recipient_id)
    assert download.url =~ attachment.storage_key
    assert download.filename == "scan.pdf"
    assert download.content_type == "application/pdf"
    assert download.size_bytes == 1_024
    assert %DateTime{} = download.expires_at

    assert {:error, :attachment_not_found} =
             Attachments.authorize_download(attachment.id, Ecto.UUID.generate())

    assert {:ok, deletion} = Attachments.delete_attachment(attachment.id, sender_id)
    assert deletion.deletion_state == "deletion_pending"

    assert_enqueued(worker: DeletionWorker, args: %{attachment_id: attachment.id})

    assert {:error, :attachment_not_found} =
             Attachments.authorize_download(attachment.id, recipient_id)
  end

  describe "allocate" do
    setup do
      owner_id = Ecto.UUID.generate()
      %{owner_id: owner_id, room: direct_room_fixture(owner_id, Ecto.UUID.generate())}
    end

    test "requires both checksums", %{owner_id: owner_id, room: room} do
      for key <- ["checksum_sha256", "checksum_md5"] do
        assert {:error, :invalid_checksum} =
                 Attachments.allocate(room.id, owner_id, [Map.delete(file_attrs(), key)])
      end

      assert {:error, :invalid_checksum} =
               Attachments.allocate(room.id, owner_id, [
                 Map.put(file_attrs(), "checksum_md5", "not-hex")
               ])
    end

    test "storage is required", %{owner_id: owner_id, room: room} do
      with_storage_adapter(nil, fn ->
        assert {:error, :storage_not_configured} =
                 Attachments.allocate(room.id, owner_id, [file_attrs()])

        assert {:error, :storage_not_configured} =
                 Attachments.complete(Ecto.UUID.generate(), owner_id)
      end)
    end

    test "the storage prefix leads the key", %{owner_id: owner_id, room: room} do
      with_storage_adapter(Memory, [prefix: "prod/"], fn ->
        assert {:ok, [allocation]} = Attachments.allocate(room.id, owner_id, [file_attrs()])
        assert allocation.storage_key == "prod/attachments/#{room.id}/#{allocation.id}"
      end)
    end
  end

  describe "complete" do
    setup do
      owner_id = Ecto.UUID.generate()
      room = direct_room_fixture(owner_id, Ecto.UUID.generate())
      body = :binary.copy("a", 1_024)
      {:ok, [allocation]} = Attachments.allocate(room.id, owner_id, [file_attrs(body: body)])
      md5 = allocation.upload.headers["content-md5"]
      %{owner_id: owner_id, room: room, allocation: allocation, body: body, md5: md5}
    end

    test "a missing object is incomplete and the session stays allocated", ctx do
      assert {:error, :upload_incomplete} = Attachments.complete(ctx.allocation.id, ctx.owner_id)
      assert Repo.get!(UploadSession, ctx.allocation.id).state == "allocated"
    end

    test "a storage error is unavailable", ctx do
      Memory.stub_head(ctx.allocation.storage_key, fn -> {:error, :timeout} end)

      assert {:error, :storage_unavailable} =
               Attachments.complete(ctx.allocation.id, ctx.owner_id)

      assert Repo.get!(UploadSession, ctx.allocation.id).state == "allocated"
    end

    test "an abandoned or expired session is an invalid state", ctx do
      expired = Repo.get!(UploadSession, ctx.allocation.id)

      expired
      |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -1, :hour))
      |> Repo.update!()

      assert {:error, :upload_invalid_state} =
               Attachments.complete(ctx.allocation.id, ctx.owner_id)

      expired
      |> Ecto.Changeset.change(state: "abandoned", expires_at: nil)
      |> Repo.update!()

      assert {:error, :upload_invalid_state} =
               Attachments.complete(ctx.allocation.id, ctx.owner_id)
    end

    test "a sweep between head and update is an invalid state", ctx do
      :ok = Memory.put(ctx.allocation.storage_key, ctx.body, ctx.md5)

      Memory.stub_head(ctx.allocation.storage_key, fn ->
        Repo.get!(UploadSession, ctx.allocation.id)
        |> Ecto.Changeset.change(state: "abandoned")
        |> Repo.update!()

        {:ok, %{size: 1_024, content_type: "application/pdf"}}
      end)

      assert {:error, :upload_invalid_state} =
               Attachments.complete(ctx.allocation.id, ctx.owner_id)
    end

    test "a size mismatch abandons the session and leaves a deletion job", ctx do
      Memory.stub_head(ctx.allocation.storage_key, fn ->
        {:ok, %{size: 10, content_type: "application/pdf"}}
      end)

      assert {:error, :verification_mismatch} =
               Attachments.complete(ctx.allocation.id, ctx.owner_id)

      assert Repo.get!(UploadSession, ctx.allocation.id).state == "abandoned"
      assert_enqueued(worker: DeleteObjectWorker, args: %{key: ctx.allocation.storage_key})
    end

    test "a content type mismatch abandons the session", ctx do
      Memory.stub_head(ctx.allocation.storage_key, fn ->
        {:ok, %{size: 1_024, content_type: "image/png"}}
      end)

      assert {:error, :verification_mismatch} =
               Attachments.complete(ctx.allocation.id, ctx.owner_id)

      assert Repo.get!(UploadSession, ctx.allocation.id).state == "abandoned"
      assert_enqueued(worker: DeleteObjectWorker, args: %{key: ctx.allocation.storage_key})
    end

    test "completing twice returns the same response", ctx do
      :ok = Memory.put(ctx.allocation.storage_key, ctx.body, ctx.md5)
      assert {:ok, first} = Attachments.complete(ctx.allocation.id, ctx.owner_id)
      assert {:ok, second} = Attachments.complete(ctx.allocation.id, ctx.owner_id)
      assert {first.id, first.state} == {second.id, second.state}
      assert second.state == "verified"
    end

    test "another user's session is not found", ctx do
      :ok = Memory.put(ctx.allocation.storage_key, ctx.body, ctx.md5)

      assert {:error, :upload_not_found} =
               Attachments.complete(ctx.allocation.id, Ecto.UUID.generate())

      assert {:error, :upload_not_found} = Attachments.complete("nope", ctx.owner_id)
      assert Repo.get!(UploadSession, ctx.allocation.id).state == "allocated"
    end
  end

  test "attach takes the room lock before the message lock" do
    # Needs real connections, so the sandbox runs in :auto mode and the test cleans up
    # after itself. The test holds the room lock and waits until attach is blocked on it.
    # Locking the message then succeeds only if attach does not already hold the message,
    # which is the room-then-message order edit uses. Before the fix attach held the
    # message and waited for the room, so this lock hit lock_timeout or a deadlock.
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    sender_id = Ecto.UUID.generate()
    room = direct_room_fixture(sender_id, Ecto.UUID.generate())

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
      Repo.delete_all(from r in Narada.Chat.Room, where: r.id == ^room.id)
      # The module is async: false, so every committed job here is this test's.
      Repo.delete_all(Oban.Job)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    allocation = verified_upload!(room.id, sender_id)
    {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "locked"})

    {:ok, {:ok, task}} =
      Repo.transaction(fn ->
        Repo.query!("SELECT 1 FROM rooms WHERE id = $1 FOR UPDATE", [Ecto.UUID.dump!(room.id)])

        task =
          Task.async(fn ->
            Attachments.attach(message.id, sender_id, [allocation.id], Ecto.UUID.generate())
          end)

        wait_for_blocked_backend()

        Repo.query!("SET LOCAL lock_timeout = '2s'")

        Repo.query!("SELECT 1 FROM messages WHERE id = $1 FOR UPDATE", [
          Ecto.UUID.dump!(message.id)
        ])

        {:ok, task}
      end)

    assert {:ok, [_attachment]} = Task.await(task, 10_000)
  end

  test "download is refused without storage" do
    sender_id = Ecto.UUID.generate()
    room = direct_room_fixture(sender_id, Ecto.UUID.generate())
    allocation = verified_upload!(room.id, sender_id)
    {:ok, message} = Chat.send_message(room.id, sender_id, %Send{body: "file"})

    {:ok, [attachment]} =
      Attachments.attach(message.id, sender_id, [allocation.id], Ecto.UUID.generate())

    with_storage_adapter(nil, fn ->
      assert {:error, :storage_not_configured} =
               Attachments.authorize_download(attachment.id, sender_id)
    end)
  end

  test "rejects oversized batches and files" do
    assert {:error, :invalid_file_count} =
             Attachments.allocate(
               Ecto.UUID.generate(),
               Ecto.UUID.generate(),
               List.duplicate(%{}, 11)
             )
  end

  test "allocation is refused in a frozen room" do
    owner_id = Ecto.UUID.generate()
    room = direct_room_fixture(owner_id, Ecto.UUID.generate())

    assert {:ok, [_allocation]} = Attachments.allocate(room.id, owner_id, [file_attrs()])

    room = freeze_room!(room)
    assert {:error, :room_frozen} = Attachments.allocate(room.id, owner_id, [file_attrs()])
  end

  test "attach requires an owned nondeleted message in the upload room" do
    owner_id = Ecto.UUID.generate()
    other_id = Ecto.UUID.generate()

    room = direct_room_fixture(owner_id, other_id)

    allocation = verified_upload!(room.id, owner_id)
    {:ok, other_message} = Chat.send_message(room.id, other_id, %Send{body: "not yours"})

    assert {:error, :message_not_found} =
             Attachments.attach(
               other_message.id,
               owner_id,
               [allocation.id],
               Ecto.UUID.generate()
             )

    {:ok, own_message} = Chat.send_message(room.id, owner_id, %Send{body: "deleted"})
    own_message |> Message.changeset(%{deleted_at: DateTime.utc_now()}) |> Repo.update!()

    assert {:error, :message_not_found} =
             Attachments.attach(
               own_message.id,
               owner_id,
               [allocation.id],
               Ecto.UUID.generate()
             )

    other_room = direct_room_fixture(owner_id, Ecto.UUID.generate())

    other_allocation = verified_upload!(other_room.id, owner_id)
    {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "wrong room"})

    assert {:error, :upload_invalid_state} =
             Attachments.attach(
               message.id,
               owner_id,
               [other_allocation.id],
               Ecto.UUID.generate()
             )
  end

  test "attach rechecks the frozen state" do
    owner_id = Ecto.UUID.generate()
    room = direct_room_fixture(owner_id, Ecto.UUID.generate())

    second = verified_upload!(room.id, owner_id, filename: "second.pdf")
    {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "files"})

    freeze_room!(room)

    assert {:error, :room_frozen} =
             Attachments.attach(message.id, owner_id, [second.id], Ecto.UUID.generate())
  end

  # Waits until another backend is blocked on a lock this connection holds.
  defp wait_for_blocked_backend(attempts \\ 100) do
    %{rows: [[blocked]]} =
      Repo.query!(
        "SELECT count(*) FROM pg_stat_activity WHERE pg_backend_pid() = ANY(pg_blocking_pids(pid))"
      )

    cond do
      blocked > 0 ->
        :ok

      attempts == 0 ->
        flunk("attach never blocked on the room lock")

      true ->
        Process.sleep(50)
        wait_for_blocked_backend(attempts - 1)
    end
  end

  defp with_storage_adapter(adapter, fun), do: with_storage_adapter(adapter, [], fun)

  defp with_storage_adapter(adapter, opts, fun) do
    previous = Application.get_env(:narada, Narada.Storage)

    Application.put_env(
      :narada,
      Narada.Storage,
      Keyword.merge([adapter: adapter, prefix: ""], opts)
    )

    try do
      fun.()
    after
      Application.put_env(:narada, Narada.Storage, previous)
    end
  end

  describe "send with attachments" do
    setup do
      owner_id = Ecto.UUID.generate()
      peer_id = Ecto.UUID.generate()
      %{owner_id: owner_id, peer_id: peer_id, room: direct_room_fixture(owner_id, peer_id)}
    end

    test "creates the message and its attachments in client order, without a custom or event write",
         ctx do
      %{owner_id: owner_id, room: room} = ctx
      first = verified_upload!(room.id, owner_id, filename: "first.pdf")
      second = verified_upload!(room.id, owner_id, filename: "second.pdf")

      params = %Send{
        body: "two files",
        client_message_id: Ecto.UUID.generate(),
        attachments: [second.id, first.id]
      }

      assert {:ok, message} = Chat.send_message(room.id, owner_id, params)
      assert Enum.map(message.attachments, & &1.upload_session_id) == [second.id, first.id]
      assert Enum.map(message.attachments, & &1.position) == [0, 1]
      assert Enum.all?(message.attachments, &(&1.attached_sequence == message.sequence))
      assert message.custom == %{}

      assert Repo.all(from(s in UploadSession, select: s.state)) == ["attached", "attached"]

      assert Repo.all(from(e in RoomEvent, where: e.room_id == ^room.id, select: e.type)) ==
               ["message.created"]

      event = Repo.one!(from(e in RoomEvent, where: e.room_id == ^room.id))
      by_message = Attachments.active_by_message_ids(Repo, [message.id])
      rendered = RoomEventJSON.event(event, by_message).payload["attachments"]

      assert Enum.map(rendered, & &1["filename"]) == ["second.pdf", "first.pdf"]

      assert hd(rendered) |> Map.keys() |> Enum.sort() ==
               ~w(content_type filename id metadata size_bytes)
    end

    test "a bad session creates no message", ctx do
      %{owner_id: owner_id, peer_id: peer_id, room: room} = ctx
      good = verified_upload!(room.id, owner_id)
      foreign = verified_upload!(room.id, peer_id)
      other_room = direct_room_fixture(owner_id, Ecto.UUID.generate())
      wrong_room = verified_upload!(other_room.id, owner_id)

      {:ok, [allocated]} = Attachments.allocate(room.id, owner_id, [file_attrs()])

      {:ok, carrier} = Chat.send_message(room.id, owner_id, %Send{body: "carrier"})
      used = verified_upload!(room.id, owner_id)
      {:ok, [_]} = Attachments.attach(carrier.id, owner_id, [used.id], Ecto.UUID.generate())
      before = Repo.aggregate(Message, :count)

      for id <- [foreign.id, wrong_room.id, allocated.id, used.id, Ecto.UUID.generate()] do
        assert {:error, :upload_invalid_state} =
                 Chat.send_message(room.id, owner_id, %Send{
                   body: "x",
                   client_message_id: Ecto.UUID.generate(),
                   attachments: [good.id, id]
                 })
      end

      assert Repo.aggregate(Message, :count) == before
      assert Repo.get!(UploadSession, good.id).state == "verified"
    end

    test "storage off is refused, and a resend still returns the original", ctx do
      %{owner_id: owner_id, room: room} = ctx
      upload = verified_upload!(room.id, owner_id)

      params = %Send{
        body: "x",
        client_message_id: Ecto.UUID.generate(),
        attachments: [upload.id]
      }

      with_storage_adapter(nil, fn ->
        assert {:error, :storage_not_configured} = Chat.send_message(room.id, owner_id, params)
      end)

      assert {:ok, original} = Chat.send_message(room.id, owner_id, params)

      with_storage_adapter(nil, fn ->
        assert {:ok, again} = Chat.send_message(room.id, owner_id, params)
        assert again.id == original.id
        assert Enum.map(again.attachments, & &1.id) == Enum.map(original.attachments, & &1.id)
      end)

      assert Repo.aggregate(Message, :count) == 1

      other = verified_upload!(room.id, owner_id)

      assert {:error, :operation_conflict} =
               Chat.send_message(room.id, owner_id, %{params | attachments: [other.id]})

      assert {:error, :operation_conflict} =
               Chat.send_message(room.id, owner_id, %{params | attachments: []})
    end

    test "attach after a one-call send continues the positions", ctx do
      %{owner_id: owner_id, room: room} = ctx
      first = verified_upload!(room.id, owner_id)
      later = verified_upload!(room.id, owner_id)

      {:ok, message} =
        Chat.send_message(room.id, owner_id, %Send{body: "x", attachments: [first.id]})

      assert {:ok, [attached]} =
               Attachments.attach(message.id, owner_id, [later.id], Ecto.UUID.generate())

      assert attached.position == 1

      assert [first.id, later.id] ==
               Attachments.active_by_message_ids(Repo, [message.id])[message.id]
               |> Enum.map(& &1.upload_session_id)
    end

    test "events written before level 2 render attachments; deletions drop them out", ctx do
      %{owner_id: owner_id, room: room} = ctx
      first = verified_upload!(room.id, owner_id)
      second = verified_upload!(room.id, owner_id)

      {:ok, message} =
        Chat.send_message(room.id, owner_id, %Send{body: "x", attachments: [first.id, second.id]})

      event = Repo.one!(from(e in RoomEvent, where: e.message_id == ^message.id))
      refute Map.has_key?(event.payload, "attachments")

      render = fn ->
        RoomEventJSON.event(event, Attachments.active_by_message_ids(Repo, [message.id])).payload[
          "attachments"
        ]
      end

      assert [_, %{"id" => second_id}] = render.()

      [gone, _] = message.attachments
      assert {:ok, _} = Attachments.delete_attachment(gone.id, owner_id)
      assert [%{"id" => ^second_id}] = render.()

      assert {:ok, deleted} =
               Chat.delete_message(owner_id, room.id, %Chat.MessageParams.Delete{
                 operation_id: Ecto.UUID.generate(),
                 message_id: message.id,
                 expected_revision: 1
               })

      assert NaradaWeb.MessageJSON.message(
               Repo.preload(deleted, [:reactions, :receipts, :attachments])
             ).attachments ==
               []

      redacted = Repo.get!(RoomEvent, event.id)
      assert redacted.payload["redacted"] == true

      assert RoomEventJSON.event(redacted, Attachments.active_by_message_ids(Repo, [message.id])).payload[
               "attachments"
             ] == []
    end
  end

  describe "operator upload settings" do
    alias Narada.TestEnv

    setup do
      owner_id = Ecto.UUID.generate()
      %{owner_id: owner_id, room: direct_room_fixture(owner_id, Ecto.UUID.generate())}
    end

    test "a raised cap accepts a 26 MiB session and attachment and refuses 200 MiB", %{
      owner_id: owner_id,
      room: room
    } do
      TestEnv.put(:uploads, max_bytes: 104_857_600)
      body = :binary.copy("z", 26 * 1024 * 1024)
      allocation = verified_upload!(room.id, owner_id, body: body)
      assert Repo.get!(UploadSession, allocation.id).size_bytes == 26 * 1024 * 1024

      {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "big"})

      assert {:ok, [attachment]} =
               Attachments.attach(message.id, owner_id, [allocation.id], Ecto.UUID.generate())

      assert attachment.size_bytes == 26 * 1024 * 1024

      huge = Map.put(file_attrs(), "size_bytes", 200 * 1024 * 1024)

      assert {:error, {:file_too_large, 104_857_600}} =
               Attachments.allocate(room.id, owner_id, [huge])
    end

    test "a lowered cap refuses what fit before", %{owner_id: owner_id, room: room} do
      TestEnv.put(:uploads, max_bytes: 512)

      assert {:error, {:file_too_large, 512}} =
               Attachments.allocate(room.id, owner_id, [file_attrs()])
    end
  end
end
