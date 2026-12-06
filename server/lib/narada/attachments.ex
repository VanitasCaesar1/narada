defmodule Narada.Attachments do
  @moduledoc "Authorized upload allocation, completion, attachment, and download URLs."

  import Ecto.Query

  alias Narada.Attachments.{Attachment, DeletionWorker, UploadSession}
  alias Narada.Chat.{Message, Room, RoomMember}
  alias Narada.{Chat, Ledger, Media, Repo, Storage, Sync}
  alias Narada.Ledger.EventType
  alias Narada.Storage.DeleteObjectWorker

  @max_files 10
  @upload_ttl_s 900
  @download_ttl_s 300

  def allocate(room_id, user_id, files) when is_list(files) and length(files) in 1..@max_files do
    with :ok <- require_storage(),
         {:ok, room_id} <- cast_id(room_id, :room_not_found),
         :ok <- validate_files(files) do
      Repo.transaction(fn ->
        room =
          Repo.one(from room in Room, where: room.id == ^room_id, lock: "FOR UPDATE") ||
            Repo.rollback(:room_not_found)

        authorize_upload!(room, user_id)

        Enum.map(files, fn file ->
          session_id = Ecto.UUID.generate()
          key = Media.build_key(room.id, session_id)
          sha256 = String.downcase(file["checksum_sha256"])
          md5 = String.downcase(file["checksum_md5"])

          session =
            %UploadSession{id: session_id}
            |> UploadSession.changeset(%{
              room_id: room.id,
              user_id: user_id,
              storage_key: key,
              filename: file["filename"] || "file",
              content_type: file["content_type"],
              size_bytes: file["size_bytes"],
              checksum_sha256: sha256,
              checksum_md5: md5,
              metadata: file["metadata"] || %{},
              retention_policy: Media.retention(),
              expires_at: Media.expires_at()
            })
            |> Repo.insert!()

          upload =
            case Storage.presign_put(
                   key,
                   %{
                     content_type: session.content_type,
                     size_bytes: session.size_bytes,
                     md5_b64: Base.encode64(Base.decode16!(md5, case: :lower))
                   },
                   @upload_ttl_s
                 ) do
              {:ok, presigned} -> Map.put(presigned, :method, "PUT")
              {:error, reason} -> Repo.rollback(reason)
            end

          %{
            id: session.id,
            storage_key: session.storage_key,
            retention_policy: session.retention_policy,
            expires_at: session.expires_at,
            upload: upload
          }
        end)
      end)
    end
  end

  def allocate(_room_id, _user_id, _files), do: {:error, :invalid_file_count}

  @doc """
  Confirms that the client PUT the object: `head` (outside any transaction) must report
  the declared size and content type. The signed `content-md5` has already made the
  store reject wrong bytes.
  """
  def complete(session_id, user_id) do
    with :ok <- require_storage(),
         {:ok, session_id} <- cast_id(session_id, :upload_not_found),
         %UploadSession{user_id: ^user_id} = session <-
           Repo.get(UploadSession, session_id) || {:error, :upload_not_found} do
      complete_session(session)
    else
      {:error, _reason} = error -> error
      _ -> {:error, :upload_not_found}
    end
  end

  defp complete_session(%UploadSession{state: "verified"} = session), do: {:ok, session}

  defp complete_session(%UploadSession{state: "allocated"} = session) do
    if expired?(session) do
      {:error, :upload_invalid_state}
    else
      case Storage.head(session.storage_key) do
        {:ok, %{size: size, content_type: type}} ->
          if size == session.size_bytes and type == session.content_type,
            do: mark_verified(session),
            else: abandon_mismatch(session)

        {:error, :object_missing} ->
          {:error, :upload_incomplete}

        {:error, :storage_not_configured} ->
          {:error, :storage_not_configured}

        {:error, _reason} ->
          {:error, :storage_unavailable}
      end
    end
  end

  defp complete_session(%UploadSession{}), do: {:error, :upload_invalid_state}

  defp mark_verified(session) do
    now = DateTime.utc_now()

    {count, rows} =
      Repo.update_all(
        from(s in UploadSession,
          where: s.id == ^session.id and s.state == "allocated",
          select: s
        ),
        set: [state: "verified", verified_at: now, updated_at: now]
      )

    case {count, rows} do
      {1, [verified]} -> {:ok, verified}
      _ -> {:error, :upload_invalid_state}
    end
  end

  defp abandon_mismatch(session) do
    case abandon_session(session.id, session.user_id) do
      {:ok, _session} -> {:error, :verification_mismatch}
      {:error, _reason} -> {:error, :upload_invalid_state}
    end
  end

  defp expired?(%UploadSession{expires_at: nil}), do: false

  defp expired?(%UploadSession{expires_at: expires_at}),
    do: DateTime.compare(expires_at, DateTime.utc_now()) != :gt

  defp require_storage do
    if Storage.configured?(), do: :ok, else: {:error, :storage_not_configured}
  end

  def attach(message_id, user_id, session_ids, operation_id)
      when is_list(session_ids) and length(session_ids) in 1..@max_files do
    with {:ok, operation_id} <- cast_id(operation_id, :invalid_operation_id),
         {:ok, message_id} <- cast_id(message_id, :message_not_found),
         :ok <- check_upload_ids(session_ids) do
      result =
        Repo.transaction(fn ->
          # Lock order is room, then message, as in Chat.edit_message. The
          # room id comes from an unlocked read; the message is re-read under
          # lock and checked against it.
          room_id =
            Repo.one(
              from message in Message,
                where:
                  message.id == ^message_id and message.sender_id == ^user_id and
                    is_nil(message.deleted_at),
                select: message.room_id
            ) || Repo.rollback(:message_not_found)

          room =
            Repo.one(from room in Room, where: room.id == ^room_id, lock: "FOR UPDATE") ||
              Repo.rollback(:room_not_found)

          message =
            Repo.one(
              from message in Message,
                where:
                  message.id == ^message_id and message.sender_id == ^user_id and
                    message.room_id == ^room.id and is_nil(message.deleted_at),
                lock: "FOR UPDATE"
            ) || Repo.rollback(:message_not_found)

          authorize_upload!(room, user_id)
          request = %{message_id: message.id, upload_session_ids: session_ids}

          with {:ok, ledger} <-
                 Ledger.prepare(
                   Repo,
                   message.room_id,
                   user_id,
                   operation_id,
                   "attachment.attach",
                   request
                 ) do
            if ledger.replay do
              {list_for_message(message.id), message.room_id}
            else
              sessions = lock_sessions(Repo, session_ids, message.room_id, user_id)

              if length(sessions) != length(Enum.uniq(session_ids)),
                do: Repo.rollback(:upload_invalid_state)

              existing =
                Repo.aggregate(
                  from(attachment in Attachment,
                    where: attachment.message_id == ^message.id and is_nil(attachment.deleted_at)
                  ),
                  :count
                )

              if existing + length(sessions) > @max_files,
                do: Repo.rollback(:too_many_attachments)

              next_position =
                Repo.one(
                  from(attachment in Attachment,
                    where: attachment.message_id == ^message.id,
                    select: coalesce(max(attachment.position) + 1, 0)
                  )
                )

              attachments =
                insert_attachments!(Repo, sessions, message, ledger.sequence, next_position)

              attachment_ids = Enum.map(attachments, & &1.id)

              message
              |> Message.changeset(%{
                custom: Map.put(message.custom || %{}, "attachment_ids", attachment_ids),
                last_event_sequence: ledger.sequence
              })
              |> Repo.update!()

              {:ok, event} =
                Ledger.insert_event(Repo, %{
                  room_id: message.room_id,
                  sequence: ledger.sequence,
                  type: "attachment.attached",
                  actor_id: user_id,
                  message_id: message.id,
                  payload: EventType.attachment_attached(message.id, attachment_ids)
                })

              {:ok, _operation} =
                Ledger.record_operation(Repo, operation_id, %{
                  room_id: message.room_id,
                  actor_id: user_id,
                  operation_type: "attachment.attach",
                  request_fingerprint: ledger.fingerprint,
                  event_sequence: event.sequence,
                  message_id: message.id,
                  result: %{"attachment_ids" => attachment_ids}
                })

              member_ids = active_member_ids(Repo, message.room_id)
              {:ok, _} = Sync.append_many(Repo, member_ids, message.room_id, "room.head")
              {:ok, _job} = Ledger.enqueue_dispatch(Repo, message.room_id)
              {attachments, message.room_id}
            end
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      case result do
        {:ok, {attachments, room_id}} ->
          Ledger.dispatch(room_id)
          {:ok, attachments}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def attach(_message_id, _user_id, _session_ids, _operation_id),
    do: {:error, :invalid_file_count}

  @doc """
  Adds a `Multi.run` step that attaches the verified upload sessions `session_ids` to the
  message in `changes[message_step]`, in the transaction that creates it. `position` follows
  the list index. A session that is missing, foreign, unverified or already attached fails the
  step with `:upload_invalid_state`, as `attach/4` does. An empty list adds nothing.

  `skip?` is a function of the Multi's changes; when it returns `true` (a resend of a message
  that already has its attachments) the step checks no sessions and returns `[]`.
  """
  @spec attach_sessions_multi(
          Ecto.Multi.t(),
          term(),
          term(),
          String.t(),
          String.t(),
          [String.t()],
          keyword()
        ) :: Ecto.Multi.t()
  def attach_sessions_multi(
        multi,
        name,
        message_step,
        room_id,
        sender_id,
        session_ids,
        opts \\ []
      )

  def attach_sessions_multi(multi, _name, _message_step, _room_id, _sender_id, [], _opts),
    do: multi

  def attach_sessions_multi(multi, name, message_step, room_id, sender_id, session_ids, opts) do
    skip? = Keyword.get(opts, :skip?, fn _changes -> false end)

    Ecto.Multi.run(multi, name, fn repo, changes ->
      if skip?.(changes) do
        {:ok, []}
      else
        message = Map.fetch!(changes, message_step)
        sessions = lock_sessions(repo, session_ids, room_id, sender_id)

        if length(sessions) == length(session_ids) do
          by_id = Map.new(sessions, &{&1.id, &1})
          ordered = Enum.map(session_ids, &Map.fetch!(by_id, &1))
          {:ok, insert_attachments!(repo, ordered, message, message.sequence, 0)}
        else
          {:error, :upload_invalid_state}
        end
      end
    end)
  end

  defp insert_attachments!(repo, sessions, message, sequence, first_position) do
    sessions
    |> Enum.with_index(first_position)
    |> Enum.map(fn {session, position} ->
      attachment =
        %Attachment{}
        |> Attachment.changeset(%{
          upload_session_id: session.id,
          room_id: session.room_id,
          message_id: message.id,
          owner_id: session.user_id,
          storage_key: session.storage_key,
          filename: session.filename,
          content_type: session.content_type,
          size_bytes: session.size_bytes,
          checksum_sha256: session.checksum_sha256,
          metadata: session.metadata,
          retention_policy: session.retention_policy,
          attached_sequence: sequence,
          position: position
        })
        |> repo.insert!()

      session
      |> UploadSession.changeset(%{state: "attached"})
      |> repo.update!()

      attachment
    end)
  end

  @doc """
  The active attachments of `message_ids`, as `%{message_id => [attachment]}` in client order.
  A message with none is absent from the map.
  """
  @spec active_by_message_ids(module(), [String.t()]) :: %{String.t() => [%Attachment{}]}
  def active_by_message_ids(_repo, []), do: %{}

  def active_by_message_ids(repo, message_ids) do
    from(attachment in Attachment,
      where: attachment.message_id in ^message_ids and attachment.deletion_state == "active",
      order_by: [asc: attachment.position, asc: attachment.inserted_at]
    )
    |> repo.all()
    |> Enum.group_by(& &1.message_id)
  end

  defp cast_id(value, reason) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, reason}
    end
  end

  defp check_upload_ids(ids) do
    if Enum.all?(ids, &match?({:ok, _}, Ecto.UUID.cast(&1))),
      do: :ok,
      else: {:error, :invalid_upload_ids}
  end

  def authorize_download(attachment_id, user_id) do
    with {:ok, attachment_id} <- cast_id(attachment_id, :attachment_not_found),
         %Attachment{deleted_at: nil, deletion_state: "active"} = attachment <-
           Repo.get(Attachment, attachment_id),
         true <- Ledger.authorized_at?(attachment.room_id, user_id, attachment.attached_sequence) do
      case Storage.presign_get(
             attachment.storage_key,
             %{filename: attachment.filename, content_type: attachment.content_type},
             @download_ttl_s
           ) do
        {:ok, %{url: url, expires_at: expires_at}} ->
          {:ok,
           %{
             url: url,
             expires_at: expires_at,
             filename: attachment.filename,
             content_type: attachment.content_type,
             size_bytes: attachment.size_bytes
           }}

        {:error, reason} ->
          {:error, reason}
      end
    else
      {:error, _reason} = error -> error
      _ -> {:error, :attachment_not_found}
    end
  end

  def list_for_message(message_id) do
    from(attachment in Attachment,
      where:
        attachment.message_id == ^message_id and attachment.deletion_state == "active" and
          is_nil(attachment.deleted_at),
      order_by: [asc: attachment.inserted_at]
    )
    |> Repo.all()
  end

  def delete_attachment(attachment_id, user_id) do
    with {:ok, attachment_id} <- cast_id(attachment_id, :attachment_not_found) do
      Repo.transaction(fn -> request_user_deletion(attachment_id, user_id) end)
    end
  end

  def deletion_payload(attachment_id) do
    case Repo.get(Attachment, attachment_id) do
      %Attachment{deletion_state: "deleted"} -> {:ok, :already_deleted}
      %Attachment{deletion_state: "deletion_pending"} = attachment -> {:ok, attachment}
      %Attachment{} -> {:error, :invalid_state}
      nil -> {:error, :attachment_not_found}
    end
  end

  def confirm_deletion(attachment_id) do
    Repo.transaction(fn -> confirm_deletion_locked(attachment_id) end)
    |> case do
      {:ok, {attachment, room_id}} ->
        if room_id, do: Ledger.dispatch(room_id)
        {:ok, deletion_result(attachment)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  def record_deletion_failure(attachment_id, attempt, code, final?) do
    now = DateTime.utc_now()

    from(attachment in Attachment,
      where: attachment.id == ^attachment_id and attachment.deletion_state == "deletion_pending"
    )
    |> Repo.update_all(
      set: [
        deletion_attempts: attempt,
        deletion_last_error: code,
        deletion_failed_at: if(final?, do: now, else: nil),
        updated_at: now
      ]
    )

    :ok
  end

  def cleanup_abandoned do
    now = DateTime.utc_now()
    stale = DateTime.add(now, -24 * 60 * 60, :second)

    session_ids =
      from(session in UploadSession,
        where:
          session.state in ["allocated", "verified"] and
            (session.inserted_at < ^stale or
               (not is_nil(session.expires_at) and session.expires_at < ^now)),
        limit: 100,
        select: session.id
      )
      |> Repo.all()

    deleted =
      Enum.count(session_ids, fn session_id ->
        match?({:ok, %UploadSession{}}, abandon_session(session_id, nil))
      end)

    {deleted, nil}
  end

  def cleanup_expired do
    now = DateTime.utc_now()

    attachments =
      from(attachment in Attachment,
        join: session in UploadSession,
        on: session.id == attachment.upload_session_id,
        where:
          attachment.retention_policy == "expiring" and
            attachment.deletion_state == "active" and is_nil(attachment.deleted_at) and
            not is_nil(session.expires_at) and session.expires_at < ^now,
        limit: 100,
        select: attachment
      )
      |> Repo.all()

    Enum.reduce(attachments, 0, fn attachment, count ->
      case Repo.transaction(fn -> request_system_deletion(attachment.id) end) do
        {:ok, _attachment} -> count + 1
        {:error, _reason} -> count
      end
    end)
  end

  defp validate_files(files) do
    Enum.reduce_while(files, :ok, fn
      file, :ok when not is_map(file) ->
        {:halt, {:error, :invalid_payload}}

      file, :ok ->
        with :ok <- Media.validate_upload(file["content_type"], file["size_bytes"]),
             :ok <- validate_checksums(file) do
          {:cont, :ok}
        else
          error -> {:halt, error}
        end
    end)
  end

  defp validate_checksums(%{"checksum_sha256" => sha256, "checksum_md5" => md5})
       when is_binary(sha256) and is_binary(md5) do
    if Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, sha256) and
         Regex.match?(~r/\A[0-9a-fA-F]{32}\z/, md5),
       do: :ok,
       else: {:error, :invalid_checksum}
  end

  defp validate_checksums(_file), do: {:error, :invalid_checksum}

  defp authorize_upload!(room, user_id) do
    with true <- Chat.member?(room.id, user_id),
         :ok <- Chat.authorize_send(room, user_id) do
      :ok
    else
      false -> Repo.rollback(:not_member)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp abandon_session(session_id, user_id) do
    result =
      Repo.transaction(fn ->
        query =
          from session in UploadSession,
            where: session.id == ^session_id and session.state in ["allocated", "verified"],
            lock: "FOR UPDATE"

        query = if user_id, do: where(query, [session], session.user_id == ^user_id), else: query
        session = Repo.one(query) || Repo.rollback(:upload_not_found)

        session
        |> UploadSession.changeset(%{state: "abandoned", abandoned_at: DateTime.utc_now()})
        |> Repo.update!()
      end)

    # The object is deleted after commit, by a job that retries on storage errors.
    with {:ok, session} <- result do
      {:ok, _job} =
        %{"key" => session.storage_key} |> DeleteObjectWorker.new() |> Oban.insert()

      {:ok, session}
    end
  end

  defp lock_sessions(repo, ids, room_id, user_id) do
    from(session in UploadSession,
      where:
        session.id in ^ids and session.room_id == ^room_id and session.user_id == ^user_id and
          session.state == "verified",
      lock: "FOR UPDATE"
    )
    |> repo.all()
  end

  defp active_member_ids(repo, room_id) do
    from(member in RoomMember,
      where: member.room_id == ^room_id and is_nil(member.left_sequence),
      select: member.user_id
    )
    |> repo.all()
  end

  # The delete order of `Chat.delete_message/3`, for the attachment's message: membership and
  # the attachment itself (both `attachment_not_found`, so a stranger learns nothing), a system
  # message, ownership (`attachment_not_found`), an attachment already deleted (its result),
  # then the message rules and `Policy`.
  defp request_user_deletion(attachment_id, user_id) do
    query =
      from attachment in Attachment,
        join: message in Message,
        on: message.id == attachment.message_id and message.room_id == attachment.room_id,
        join: room in Room,
        on: room.id == attachment.room_id,
        join: member in RoomMember,
        on:
          member.room_id == attachment.room_id and member.user_id == ^user_id and
            is_nil(member.left_sequence),
        where: attachment.id == ^attachment_id,
        lock: "FOR UPDATE",
        select: {attachment, message, room}

    case Repo.one(query) do
      {%Attachment{} = attachment, message, room} ->
        with :ok <- reject_system_message(message),
             :ok <- check_owner(attachment, user_id),
             :ok <- authorize_deletion(attachment, message, room, user_id) do
          if attachment.deletion_state == "active",
            do: request_deletion(attachment, user_id),
            else: deletion_result(attachment)
        else
          {:error, reason} -> Repo.rollback(reason)
        end

      nil ->
        Repo.rollback(:attachment_not_found)
    end
  end

  # An attachment that is no longer active has nothing left to authorize: the caller gets the
  # result of the deletion that is already under way or done.
  defp authorize_deletion(%Attachment{deletion_state: "active"}, message, room, user_id),
    do: Chat.authorize_message_deletion(message, room, user_id)

  defp authorize_deletion(_attachment, _message, _room, _user_id), do: :ok

  defp reject_system_message(message),
    do: if(Chat.system_message?(message), do: {:error, :system_message}, else: :ok)

  defp check_owner(%Attachment{owner_id: user_id}, user_id), do: :ok
  defp check_owner(_attachment, _user_id), do: {:error, :attachment_not_found}

  defp request_system_deletion(attachment_id) do
    case Repo.one(
           from attachment in Attachment,
             where: attachment.id == ^attachment_id,
             lock: "FOR UPDATE"
         ) do
      %Attachment{deletion_state: "active"} = attachment -> request_deletion(attachment, nil)
      %Attachment{} = attachment -> deletion_result(attachment)
      nil -> Repo.rollback(:attachment_not_found)
    end
  end

  defp request_deletion(attachment, actor_id) do
    pending =
      attachment
      |> Attachment.changeset(%{
        deletion_state: "deletion_pending",
        deletion_requested_at: DateTime.utc_now(),
        deletion_actor_id: actor_id,
        deletion_attempts: 0,
        deletion_last_error: nil,
        deletion_failed_at: nil
      })
      |> Repo.update!()

    case %{attachment_id: pending.id} |> DeletionWorker.new() |> Oban.insert() do
      {:ok, _job} -> deletion_result(pending)
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp confirm_deletion_locked(attachment_id) do
    case Repo.one(
           from attachment in Attachment,
             where: attachment.id == ^attachment_id,
             lock: "FOR UPDATE"
         ) do
      %Attachment{deletion_state: "deleted"} = attachment ->
        {attachment, nil}

      %Attachment{deletion_state: "deletion_pending"} = attachment ->
        if room_visible?(attachment) do
          room =
            Repo.one!(
              from room in Room, where: room.id == ^attachment.room_id, lock: "FOR UPDATE"
            )

          {:ok, ledger} =
            Ledger.allocate(Repo, room, Ledger.fingerprint(%{attachment_id: attachment.id}))

          deleted = mark_deletion_confirmed!(attachment)

          {:ok, _event} =
            Ledger.insert_event(Repo, %{
              room_id: deleted.room_id,
              sequence: ledger.sequence,
              type: "attachment.deleted",
              actor_id: deleted.deletion_actor_id,
              message_id: deleted.message_id,
              payload: EventType.attachment_deleted(deleted.id, deleted.message_id)
            })

          {:ok, _} =
            Sync.append_many(
              Repo,
              active_member_ids(Repo, deleted.room_id),
              deleted.room_id,
              "room.head"
            )

          {:ok, _job} = Ledger.enqueue_dispatch(Repo, deleted.room_id)
          {deleted, deleted.room_id}
        else
          {mark_deletion_confirmed!(attachment), nil}
        end

      %Attachment{} ->
        Repo.rollback(:invalid_state)

      nil ->
        Repo.rollback(:attachment_not_found)
    end
  end

  defp mark_deletion_confirmed!(attachment) do
    attachment
    |> Attachment.changeset(%{
      deletion_state: "deleted",
      deleted_at: DateTime.utc_now(),
      deletion_last_error: nil,
      deletion_failed_at: nil
    })
    |> Repo.update!()
  end

  defp room_visible?(attachment),
    do: not is_nil(attachment.message_id) and is_integer(attachment.attached_sequence)

  defp deletion_result(attachment) do
    %{
      id: attachment.id,
      deletion_state: attachment.deletion_state,
      deletion_requested_at: attachment.deletion_requested_at,
      deleted_at: attachment.deleted_at
    }
  end
end
