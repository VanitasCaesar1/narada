defmodule Narada.Fixtures do
  @moduledoc """
  Test fixtures for rooms, members and devices.

  Rooms are built with `Chat.create_room/2` only, never through the admin upsert.
  A room has a `kind` (`"direct"` or `"group"`), and a member has the role `"member"` or
  `"admin"`. Tests that need a locked or restricted room use `freeze_room!/1`, a
  member's `send_blocked`, a room's `send_until`, or a `Narada.Policy` override.
  """

  alias Narada.{Chat, Devices, Repo}
  alias Narada.Chat.Message
  alias Narada.Chat.MessageParams.{Delete, Edit}

  @doc """
  Creates a room. `attrs` takes the `Chat.create_room/2` room attributes, `kind` among them
  (a unique `external_key` is generated when none is given); `members` is a list of
  member maps or bare user ids (which become role `"member"`).
  """
  def room_fixture(attrs, members) when is_map(attrs) and is_list(members) do
    attrs = Map.put_new_lazy(attrs, :external_key, fn -> "room-#{Ecto.UUID.generate()}" end)
    members = Enum.map(members, &member_attrs/1)
    Enum.each(members, &ensure_user!(&1.user_id))
    members = Enum.map(members, &Map.put_new(&1, :subject, subject_for(&1.user_id)))
    {:ok, room} = Chat.create_room(attrs, members)
    room
  end

  @doc "Creates a two-person direct room."
  def direct_room_fixture(user_a, user_b, attrs \\ %{}) do
    room_fixture(Map.put_new(attrs, :kind, "direct"), [user_a, user_b])
  end

  @doc """
  Creates a group room. `admin` becomes the admin; `others` (user ids or member maps)
  are plain members.
  """
  def group_room_fixture(admin, others, attrs \\ %{}) do
    admin =
      if is_binary(admin),
        do: %{user_id: admin, role: "admin"},
        else: Map.put_new(admin, :role, "admin")

    room_fixture(Map.put_new(attrs, :kind, "group"), [admin | others])
  end

  @doc """
  The subject of the fixture user `id`: `"sub-" <> id` for a UUID, and `id` itself otherwise
  (a non-UUID subject gets its user row, with a generated id, from the auth plug).
  """
  def subject_for(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> "sub-" <> uuid
      :error -> id
    end
  end

  @doc """
  Inserts a `users` row with `id = id` and `subject = "sub-" <> id` for a hs256 token,
  unless it exists. Does nothing when `id` is not a UUID.
  """
  def ensure_user!(id) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} ->
        Repo.insert!(
          %Narada.Accounts.User{id: uuid, issuer: "narada:hs256", subject: "sub-" <> uuid},
          on_conflict: :nothing
        )

        :ok

      :error ->
        :ok
    end
  end

  @doc "Creates a fixture user with a fresh UUID and returns its id."
  def user_id_fixture do
    id = Ecto.UUID.generate()
    ensure_user!(id)
    id
  end

  @doc "Registers a device for `user_id` and returns it."
  def device_fixture(user_id, attrs \\ %{}) do
    ensure_user!(user_id)

    {:ok, device} =
      Devices.register(
        user_id,
        Map.merge(
          %{"installation_id" => Ecto.UUID.generate(), "platform" => "web"},
          attrs
        )
      )

    device
  end

  @doc """
  File attributes for `Attachments.allocate/3`, with the checksums of `body` (default: 1024
  bytes of "a").
  """
  def file_attrs(opts \\ []) do
    body = Keyword.get(opts, :body, :binary.copy("a", 1_024))

    %{
      "filename" => Keyword.get(opts, :filename, "scan.pdf"),
      "content_type" => Keyword.get(opts, :content_type, "application/pdf"),
      "size_bytes" => byte_size(body),
      "checksum_sha256" => Base.encode16(:crypto.hash(:sha256, body), case: :lower),
      "checksum_md5" => Base.encode16(:crypto.hash(:md5, body), case: :lower)
    }
  end

  @doc """
  Allocates an upload, puts the bytes into `Storage.Memory` and completes it, so the
  session is `verified`. Returns the allocation. Takes the options of `file_attrs/1`.
  """
  def verified_upload!(room_id, user_id, opts \\ []) do
    body = Keyword.get(opts, :body, :binary.copy("a", 1_024))
    attrs = file_attrs(Keyword.put(opts, :body, body))

    {:ok, [allocation]} = Narada.Attachments.allocate(room_id, user_id, [attrs])
    md5_b64 = allocation.upload.headers["content-md5"]
    :ok = Narada.Storage.Memory.put(allocation.storage_key, body, md5_b64)
    {:ok, _session} = Narada.Attachments.complete(allocation.id, user_id)
    allocation
  end

  @doc "Freezes a room with a direct update (no policy path involved)."
  def freeze_room!(room) do
    room |> Ecto.Changeset.change(frozen: true) |> Repo.update!()
  end

  defp member_attrs(user_id) when is_binary(user_id), do: %{user_id: user_id, role: "member"}

  defp member_attrs(%{role: role} = member) when role in ["member", "admin"], do: member

  defp member_attrs(%{role: role}),
    do: raise(ArgumentError, "fixture role must be member or admin, got: #{inspect(role)}")

  defp member_attrs(%{} = member), do: Map.put(member, :role, "member")

  @doc """
  Edits `message_id` as `user_id` in `room_id` at the message's current revision, with a new
  operation id. `opts` takes `:revision` and `:operation_id` to override either.
  """
  def edit_message(message_id, user_id, room_id, body, opts \\ []) do
    Chat.edit_message(user_id, room_id, %Edit{
      operation_id: Keyword.get_lazy(opts, :operation_id, &Ecto.UUID.generate/0),
      message_id: message_id,
      expected_revision: Keyword.get_lazy(opts, :revision, fn -> revision!(message_id) end),
      body: body
    })
  end

  @doc "Deletes `message_id` as `user_id` the way `edit_message/5` edits it."
  def delete_message(message_id, user_id, room_id, opts \\ []) do
    Chat.delete_message(user_id, room_id, %Delete{
      operation_id: Keyword.get_lazy(opts, :operation_id, &Ecto.UUID.generate/0),
      message_id: message_id,
      expected_revision: Keyword.get_lazy(opts, :revision, fn -> revision!(message_id) end)
    })
  end

  defp revision!(message_id) do
    case Repo.get(Message, message_id) do
      %Message{revision: revision} -> revision
      nil -> 1
    end
  end
end
