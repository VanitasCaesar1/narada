defmodule NaradaWeb.AttachmentDeletionTest do
  use NaradaWeb.ConnCase, async: false
  alias Narada.Chat.MessageParams.Send
  use Oban.Testing, repo: Narada.Repo

  import ExUnit.CaptureLog

  alias Narada.Attachments.{Attachment, UploadSession}
  alias Narada.Attachments.DeletionWorker
  alias Narada.Chat.RoomEvent
  alias Narada.{Attachments, Chat, Repo, TestToken}
  alias Narada.Storage.{DeleteObjectWorker, Memory}

  describe "DELETE /api/v1/attachments/:id" do
    test "requires authentication and hides an attachment from another room member", %{conn: conn} do
      %{attachment: attachment, other_id: other_id} = attachment_fixture()

      assert conn
             |> delete(~p"/api/v1/attachments/#{attachment.id}")
             |> json_response(401)

      response =
        conn
        |> authorize(other_id)
        |> delete(~p"/api/v1/attachments/#{attachment.id}")
        |> json_response(404)

      assert %{"error" => %{"code" => "attachment_not_found", "status" => 404}} = response
      assert Repo.get!(Attachment, attachment.id).deletion_state == "active"
    end

    test "rejects an attachment whose message belongs to another room", %{conn: conn} do
      fixture = attachment_fixture()
      owner_id = fixture.owner_id

      other_room = direct_room_fixture(owner_id, Ecto.UUID.generate())

      fixture.attachment
      |> Attachment.changeset(%{room_id: other_room.id})
      |> Repo.update!()

      conn =
        conn
        |> authorize(owner_id)
        |> delete(~p"/api/v1/attachments/#{fixture.attachment.id}")

      assert json_response(conn, 404)["error"]["code"] == "attachment_not_found"
      assert Repo.get!(Attachment, fixture.attachment.id).deletion_state == "active"
    end

    test "attachments in a frozen room are immutable", %{conn: conn} do
      fixture = attachment_fixture()
      freeze_room!(fixture.room)

      conn =
        conn
        |> authorize(fixture.owner_id)
        |> delete(~p"/api/v1/attachments/#{fixture.attachment.id}")

      assert %{"error" => %{"code" => "room_frozen", "status" => 403}} = json_response(conn, 403)

      refute_enqueued(worker: DeletionWorker, args: %{attachment_id: fixture.attachment.id})
    end

    test "enforces the message deletion window", %{conn: conn} do
      fixture = attachment_fixture()
      old = DateTime.add(DateTime.utc_now(), -3_601, :second)
      fixture.message |> Ecto.Changeset.change(inserted_at: old) |> Repo.update!()

      conn =
        conn
        |> authorize(fixture.owner_id)
        |> delete(~p"/api/v1/attachments/#{fixture.attachment.id}")

      assert json_response(conn, 403)["error"]["code"] == "delete_window_closed"
      refute_enqueued(worker: DeletionWorker, args: %{attachment_id: fixture.attachment.id})
    end

    test "is idempotent, retries transient backend failure, and confirms missing objects", %{
      conn: conn
    } do
      fixture = attachment_fixture()
      path = ~p"/api/v1/attachments/#{fixture.attachment.id}"

      first = conn |> authorize(fixture.owner_id) |> delete(path) |> json_response(202)
      second = build_conn() |> authorize(fixture.owner_id) |> delete(path) |> json_response(202)

      assert first == second
      assert first["data"]["deletion_state"] == "deletion_pending"
      refute Map.has_key?(first["data"], "storage_key")
      assert length(all_enqueued(worker: DeletionWorker)) == 1

      Memory.stub_delete(fixture.attachment.storage_key, fn ->
        {:error, {:provider, fixture.attachment.storage_key}}
      end)

      {retry_result, log} =
        with_log(fn ->
          perform_job(DeletionWorker, %{attachment_id: fixture.attachment.id})
        end)

      assert retry_result == {:error, :storage_unavailable}
      refute log =~ fixture.attachment.storage_key
      refute inspect(retry_result) =~ fixture.attachment.storage_key

      pending = Repo.get!(Attachment, fixture.attachment.id)
      assert pending.deletion_state == "deletion_pending"
      assert pending.deletion_attempts == 1
      assert pending.deletion_last_error == "storage_unavailable"
      assert is_nil(pending.deleted_at)

      assert Memory.object(fixture.attachment.storage_key)

      assert {:ok, %{deletion_state: "deleted"}} =
               perform_job(DeletionWorker, %{attachment_id: fixture.attachment.id})

      refute Memory.object(fixture.attachment.storage_key)

      deleted = Repo.get!(Attachment, fixture.attachment.id)
      assert deleted.deletion_state == "deleted"
      assert deleted.deleted_at

      assert Repo.get_by(RoomEvent,
               room_id: fixture.room.id,
               type: "attachment.deleted",
               message_id: fixture.message.id
             )

      repeated = build_conn() |> authorize(fixture.owner_id) |> delete(path) |> json_response(200)
      assert repeated["data"]["deletion_state"] == "deleted"

      assert {:ok, :already_deleted} =
               perform_job(DeletionWorker, %{attachment_id: fixture.attachment.id})
    end

    test "records and emits dead-letter observability without storage keys", %{conn: conn} do
      fixture = attachment_fixture()

      conn
      |> authorize(fixture.owner_id)
      |> delete(~p"/api/v1/attachments/#{fixture.attachment.id}")
      |> json_response(202)

      handler_id = "attachment-dead-letter-#{Ecto.UUID.generate()}"
      test_pid = self()

      :ok =
        :telemetry.attach(
          handler_id,
          [:narada, :attachments, :deletion, :dead_letter],
          fn event, measurements, metadata, _config ->
            send(test_pid, {:telemetry, event, measurements, metadata})
          end,
          nil
        )

      on_exit(fn -> :telemetry.detach(handler_id) end)

      Memory.stub_delete(fixture.attachment.storage_key, fn ->
        {:error, {:provider, fixture.attachment.storage_key}}
      end)

      {result, log} =
        with_log(fn ->
          perform_job(
            DeletionWorker,
            %{attachment_id: fixture.attachment.id},
            attempt: 10
          )
        end)

      assert result == {:error, :storage_unavailable}
      refute log =~ fixture.attachment.storage_key

      failed = Repo.get!(Attachment, fixture.attachment.id)
      assert failed.deletion_state == "deletion_pending"
      assert failed.deletion_attempts == 10
      assert failed.deletion_last_error == "storage_unavailable"
      assert failed.deletion_failed_at
      assert is_nil(failed.deleted_at)

      assert_receive {:telemetry, [:narada, :attachments, :deletion, :dead_letter], %{count: 1},
                      %{attachment_id: id, attempt: 10}}

      assert id == fixture.attachment.id
    end
  end

  describe "unattached upload deletion" do
    test "a mismatching upload is abandoned and its object is deleted by a job" do
      owner_id = Ecto.UUID.generate()
      room = direct_room_fixture(owner_id, Ecto.UUID.generate())
      {:ok, [allocation]} = Attachments.allocate(room.id, owner_id, [file_attrs()])
      assert String.starts_with?(allocation.storage_key, "attachments/")

      :ok =
        Memory.put(
          allocation.storage_key,
          "too short",
          Base.encode64(:crypto.hash(:md5, "too short"))
        )

      assert {:error, :verification_mismatch} = Attachments.complete(allocation.id, owner_id)
      assert Repo.get!(UploadSession, allocation.id).state == "abandoned"
      assert_enqueued(worker: DeleteObjectWorker, args: %{key: allocation.storage_key})

      assert :ok = perform_job(DeleteObjectWorker, %{key: allocation.storage_key})
      refute Memory.object(allocation.storage_key)
    end

    test "cleanup abandons stale verified unattached sessions and enqueues object deletion" do
      owner_id = Ecto.UUID.generate()

      room = direct_room_fixture(owner_id, Ecto.UUID.generate())

      allocation = verified_upload!(room.id, owner_id)

      Repo.get!(UploadSession, allocation.id)
      |> Ecto.Changeset.change(inserted_at: DateTime.add(DateTime.utc_now(), -25, :hour))
      |> Repo.update!()

      assert {1, nil} = Attachments.cleanup_abandoned()
      assert Repo.get!(UploadSession, allocation.id).state == "abandoned"
      assert_enqueued(worker: DeleteObjectWorker, args: %{key: allocation.storage_key})
    end

    test "cleanup abandons expired allocated sessions" do
      owner_id = Ecto.UUID.generate()
      room = direct_room_fixture(owner_id, Ecto.UUID.generate())
      {:ok, [allocation]} = Attachments.allocate(room.id, owner_id, [file_attrs()])

      Repo.get!(UploadSession, allocation.id)
      |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -1, :hour))
      |> Repo.update!()

      assert {1, nil} = Attachments.cleanup_abandoned()
      assert Repo.get!(UploadSession, allocation.id).state == "abandoned"
      assert_enqueued(worker: DeleteObjectWorker, args: %{key: allocation.storage_key})
    end

    test "with storage unconfigured the attachment deletion job cancels with a log line" do
      fixture = attachment_fixture()

      Attachments.delete_attachment(fixture.attachment.id, fixture.owner_id)
      previous = Application.get_env(:narada, Narada.Storage)
      Application.put_env(:narada, Narada.Storage, adapter: nil, prefix: "")
      on_exit(fn -> Application.put_env(:narada, Narada.Storage, previous) end)

      {result, log} =
        with_log(fn ->
          perform_job(DeletionWorker, %{attachment_id: fixture.attachment.id})
        end)

      assert {:cancel, "storage_not_configured"} = result
      assert log =~ "storage is not configured"
    end
  end

  describe "expiring retention" do
    setup do
      previous = Application.get_env(:narada, :attachment_retention_days)
      Application.put_env(:narada, :attachment_retention_days, 30)

      on_exit(fn -> Application.put_env(:narada, :attachment_retention_days, previous) end)
    end

    test "cleanup_expired deletes only expired expiring attachments" do
      fixture = attachment_fixture()
      assert fixture.attachment.retention_policy == "expiring"

      assert Attachments.cleanup_expired() == 0

      Repo.get!(UploadSession, fixture.attachment.upload_session_id)
      |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -1, :hour))
      |> Repo.update!()

      assert Attachments.cleanup_expired() == 1

      assert Repo.get!(Attachment, fixture.attachment.id).deletion_state ==
               "deletion_pending"
    end

    test "cleanup_expired leaves permanent attachments alone" do
      Application.put_env(:narada, :attachment_retention_days, nil)
      fixture = attachment_fixture()
      assert fixture.attachment.retention_policy == "permanent"

      Repo.get!(UploadSession, fixture.attachment.upload_session_id)
      |> Ecto.Changeset.change(expires_at: DateTime.add(DateTime.utc_now(), -1, :hour))
      |> Repo.update!()

      assert Attachments.cleanup_expired() == 0
    end
  end

  defp attachment_fixture do
    owner_id = Ecto.UUID.generate()
    other_id = Ecto.UUID.generate()

    room =
      direct_room_fixture(owner_id, other_id, %{
        external_key: "attachment-delete-#{Ecto.UUID.generate()}"
      })

    allocation =
      verified_upload!(room.id, owner_id,
        filename: "private-scan.pdf",
        body: :binary.copy("b", 128)
      )

    {:ok, message} = Chat.send_message(room.id, owner_id, %Send{body: "private attachment"})

    {:ok, [attachment]} =
      Attachments.attach(message.id, owner_id, [allocation.id], Ecto.UUID.generate())

    %{
      attachment: attachment,
      message: message,
      room: room,
      owner_id: owner_id,
      other_id: other_id
    }
  end

  defp authorize(conn, user_id) do
    put_req_header(conn, "authorization", "Bearer #{TestToken.sign(user_id)}")
  end
end
