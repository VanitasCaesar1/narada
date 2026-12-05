defmodule Narada.Chat do
  @moduledoc "Rooms, members, messages, receipts, reactions."
  import Ecto.Query

  alias Ecto.Multi
  alias Narada.Chat.MessageNotificationWorker
  alias Narada.Repo

  # Sobelow reads @sobelow_skip from the source; registering it stops the compiler warning that
  # the attribute is never read.
  Module.register_attribute(__MODULE__, :sobelow_skip, persist: true)

  alias Narada.Chat.{
    Message,
    MessageHide,
    Reaction,
    Receipt,
    Room,
    RoomEvent,
    RoomMember
  }

  alias Narada.{Accounts, Ledger, Policy, Presence, Push, Sync}
  alias Phoenix.PubSub

  @max_members 100
  @topic_prefix "chat:room:"
  @inbox_topic_prefix "chat:inbox:"
  @search_cursor_salt "room search v1"

  def topic(room_id), do: @topic_prefix <> to_string(room_id)
  def inbox_topic(user_id), do: @inbox_topic_prefix <> to_string(user_id)

  ## Rooms

  @doc """
  Creates or updates the room named by `external_key` from the admin API's request body
  (`params` is string-keyed). Returns `{:ok, room, :created | :updated}`.

  A new room goes through `create_room/3`, which ignores an `external_key` conflict so two
  first upserts never fail: the loser applies its input to the winner's room. For an existing
  room every input is validated before any write. The settings are then applied in one
  transaction, and each member runs in its own transaction, so broadcasts fire only for
  committed state. An upsert that changes nothing writes nothing.
  """
  def upsert_room_by_key(external_key, params) when is_map(params) do
    # The members list is length-checked first: parsing builds error-key atoms per element, so
    # an unbounded client list must not reach it.
    with :ok <- check_members_param_size(params),
         {:ok, input} <- parse_upsert(external_key, params) do
      do_upsert(input, 2)
    end
  end

  defp check_members_param_size(%{"members" => list}) when is_list(list),
    do: check_create_limit(list)

  defp check_members_param_size(_params), do: :ok

  defp do_upsert(input, retries) do
    case get_room_by_external_key(input.external_key) do
      nil ->
        case create_from_upsert(input) do
          {:error, :exists} when retries > 0 -> do_upsert(input, retries - 1)
          other -> other
        end

      %Room{} = room ->
        update_from_upsert(room, input)
    end
  end

  defp create_from_upsert(%{kind: kind, members: members} = input) do
    with :ok <- check_create_shape(kind, members),
         :ok <- check_member_roles(kind, members),
         :ok <- check_create_limit(members),
         {:ok, member_attrs} <- build_create_members(members) do
      attrs =
        input.settings
        |> Map.put("kind", kind)
        |> Map.put("external_key", input.external_key)

      case create_room(attrs, member_attrs, ignore_conflict: true) do
        {:ok, room} -> {:ok, room, :created}
        {:error, _} = error -> error
      end
    end
  end

  defp check_create_shape(nil, _members), do: invalid(:kind, "is required to create a room")
  defp check_create_shape(_kind, nil), do: invalid(:members, "is required to create a room")

  defp check_create_shape("direct", members) do
    if length(members) == 2,
      do: :ok,
      else: invalid(:members, "a direct room needs exactly 2 distinct subjects")
  end

  defp check_create_shape("group", members) do
    cond do
      members == [] ->
        invalid(:members, "a group needs at least 1 member")

      not Enum.any?(members, &(Map.get(&1, :role) == "admin")) ->
        invalid(:members, "a group needs at least 1 admin")

      true ->
        :ok
    end
  end

  defp check_create_limit(members) do
    if length(members) > @max_members, do: {:error, :member_limit}, else: :ok
  end

  defp build_create_members(members) do
    Enum.reduce_while(members, {:ok, []}, fn member, {:ok, acc} ->
      case Accounts.ensure_user(member.subject) do
        {:ok, user} ->
          attrs = %{
            user_id: user.id,
            role: Map.get(member, :role, "member"),
            send_blocked: Map.get(member, :send_blocked, false),
            display_name: Map.get(member, :display_name, user.display_name),
            avatar_url: Map.get(member, :avatar_url, user.avatar_url)
          }

          {:cont, {:ok, [attrs | acc]}}

        {:error, _} = error ->
          {:halt, error}
      end
    end)
    |> case do
      {:ok, attrs} -> {:ok, Enum.reverse(attrs)}
      error -> error
    end
  end

  defp update_from_upsert(%Room{} = room, input) do
    members = input.members || []

    with :ok <- check_kind(room, input.kind),
         :ok <- check_settings(room, input.settings),
         :ok <- check_member_roles(room.kind, members),
         :ok <- plan_members(room, input.members),
         {:ok, _room} <- apply_room_settings(room, input.settings),
         :ok <- apply_members(room, members) do
      {:ok, get_room(room.id), :updated}
    end
  end

  defp check_kind(_room, nil), do: :ok
  defp check_kind(%Room{kind: kind}, kind), do: :ok
  defp check_kind(_room, _kind), do: {:error, :kind_mismatch}

  defp check_settings(_room, settings) when map_size(settings) == 0, do: :ok

  defp check_settings(room, settings) do
    case Room.changeset(room, settings) do
      %{valid?: true} -> :ok
      changeset -> {:error, changeset}
    end
  end

  # The atoms are error keys built from a list index, which is below @max_members because
  # upsert_room_by_key/2 rejects a longer list first, and a room kind that the code defines.
  # The DOS.BinToAtom finding is skipped for that reason.
  @sobelow_skip ["DOS.BinToAtom"]
  defp check_member_roles(kind, members) do
    roles = kind |> Policy.profile() |> Map.keys()

    errors =
      members
      |> Enum.with_index()
      |> Enum.flat_map(fn {member, index} ->
        case Map.get(member, :role) do
          nil ->
            []

          role ->
            if role in roles,
              do: [],
              else: [{:"members.#{index}.role", "is not available in a #{kind} room"}]
        end
      end)

    if errors == [], do: :ok, else: {:error, errors_changeset(errors)}
  end

  # Checks the member rules against the room as it is, before any write.
  defp plan_members(_room, nil), do: :ok
  defp plan_members(%Room{kind: "group"}, []), do: :ok

  defp plan_members(%Room{kind: "direct"} = room, members) do
    current =
      from(member in RoomMember,
        join: user in Narada.Accounts.User,
        on: user.id == member.user_id,
        where: member.room_id == ^room.id,
        distinct: true,
        select: user.subject
      )
      |> Repo.all()
      |> Enum.sort()

    listed = members |> Enum.map(& &1.subject) |> Enum.sort()
    if listed == current, do: :ok, else: {:error, :direct_members_fixed}
  end

  defp plan_members(%Room{kind: "group"} = room, members) do
    users = Accounts.users_by_subjects(Enum.map(members, & &1.subject))
    current = Map.new(room.members, &{&1.user_id, &1.role})

    projected =
      Enum.reduce(members, current, fn member, acc ->
        user_id =
          case users[member.subject] do
            nil -> {:new, member.subject}
            user -> user.id
          end

        role = Map.get(member, :role) || Map.get(acc, user_id, "member")
        Map.put(acc, user_id, role)
      end)

    admins = fn roles -> roles |> Map.values() |> Enum.count(&(&1 == "admin")) end

    cond do
      map_size(projected) > @max_members -> {:error, :member_limit}
      admins.(projected) == 0 and admins.(current) > 0 -> {:error, :last_admin}
      true -> :ok
    end
  end

  # Promotions go first, so a request that swaps the admin never passes through a room
  # without one.
  defp apply_members(room, members) do
    members
    |> Enum.sort_by(&(Map.get(&1, :role) != "admin"))
    |> Enum.reduce_while(:ok, fn member, :ok ->
      with {:ok, user} <- Accounts.ensure_user(member.subject),
           {:ok, _member, _status} <-
             put_member(room, member |> Map.delete(:subject) |> Map.put(:user_id, user.id)) do
        {:cont, :ok}
      else
        {:error, _} = error -> {:halt, error}
      end
    end)
  end

  defp apply_room_settings(room, settings) when map_size(settings) == 0, do: {:ok, room}

  defp apply_room_settings(%Room{id: room_id}, settings) do
    result =
      Repo.transaction(fn ->
        locked = Repo.one!(from r in Room, where: r.id == ^room_id, lock: "FOR UPDATE")
        changeset = Room.changeset(locked, settings)

        if not changeset.valid?, do: Repo.rollback(changeset)

        changes = Map.take(changeset.changes, [:name, :frozen, :send_until])

        if changes == %{} do
          {locked, false}
        else
          changed =
            for key <- [:name, :frozen, :send_until],
                is_map_key(changes, key),
                do: Atom.to_string(key)

          {:ok, ledger} =
            Ledger.allocate(Repo, locked, Ledger.fingerprint(%{room_updated: changes}))

          updated = ledger.room |> Room.changeset(changes) |> Repo.update!()

          {:ok, _event} =
            Ledger.insert_event(Repo, %{
              room_id: room_id,
              sequence: ledger.sequence,
              type: "room.updated",
              actor_id: Accounts.system_user_id(),
              payload: %{
                room_id: room_id,
                name: updated.name,
                frozen: updated.frozen,
                send_until: updated.send_until && DateTime.to_iso8601(updated.send_until),
                changed: changed
              }
            })

          member_ids = active_member_ids(Repo, room_id)
          {:ok, _} = Sync.append_many(Repo, member_ids, room_id, "room.updated")
          {:ok, _} = Sync.append_many(Repo, member_ids, room_id, "room.head")
          {:ok, _job} = Ledger.enqueue_dispatch(Repo, room_id)
          {updated, true}
        end
      end)

    case result do
      {:ok, {room, true}} ->
        Ledger.dispatch(room_id)
        broadcast_inbox_for_room(room_id, "room.updated")
        {:ok, room}

      {:ok, {room, false}} ->
        {:ok, room}

      {:error, _} = error ->
        error
    end
  end

  ## Admin request parsing

  @key_format ~r/\A[A-Za-z0-9._:-]{1,200}\z/
  @member_keys ~w(role display_name avatar_url send_blocked)

  defp parse_upsert(external_key, params) do
    kind = params["kind"]

    errors =
      []
      |> add_error_if(
        not (is_binary(external_key) and Regex.match?(@key_format, external_key)),
        :external_key,
        "must be 1 to 200 characters of A-Z a-z 0-9 . _ : -"
      )
      |> add_error_if(
        Map.has_key?(params, "frozen") and is_nil(params["frozen"]),
        :frozen,
        "must not be null"
      )
      |> add_error_if(
        Map.has_key?(params, "kind") and kind not in ["direct", "group"],
        :kind,
        "must be direct or group"
      )

    settings = Map.take(params, ["name", "frozen", "send_until"])

    errors =
      errors ++
        case Room.changeset(
               %Room{},
               Map.merge(%{"kind" => "group", "external_key" => "k"}, settings)
             ) do
          %{valid?: true} ->
            []

          changeset ->
            changeset
            |> changeset_errors()
            |> Enum.reject(fn {f, _} -> f in [:kind, :external_key] end)
        end

    {members, member_errors} =
      case Map.fetch(params, "members") do
        :error -> {nil, []}
        {:ok, list} when is_list(list) -> parse_members(list)
        {:ok, _} -> {nil, [{:members, "must be a list"}]}
      end

    errors = errors ++ member_errors

    if errors == [] do
      {:ok, %{external_key: external_key, kind: kind, settings: settings, members: members}}
    else
      {:error, errors_changeset(errors)}
    end
  end

  defp parse_members(list) do
    parsed =
      list
      |> Enum.with_index()
      |> Enum.map(fn {item, index} -> parse_member(item, "members.#{index}.") end)

    errors =
      Enum.flat_map(parsed, fn
        {:error, errs} -> errs
        _ -> []
      end)

    members = for {:ok, member} <- parsed, do: member

    subjects = Enum.map(members, & &1.subject)

    errors =
      if length(Enum.uniq(subjects)) == length(subjects),
        do: errors,
        else: errors ++ [{:members, "has duplicate subjects"}]

    {members, errors}
  end

  # `prefix` is set by the callers in this module and `key` comes from @member_keys. The
  # index in the prefix is below @max_members: upsert_room_by_key/2 rejects a longer list
  # before parsing. The DOS.BinToAtom finding is skipped for that reason.
  @sobelow_skip ["DOS.BinToAtom"]
  defp parse_member(%{} = item, prefix) do
    subject = item["subject"]

    errors =
      add_error_if(
        [],
        not (is_binary(subject) and byte_size(subject) in 1..255),
        :"#{prefix}subject",
        "must be 1 to 255 bytes"
      )

    {member, errors} =
      Enum.reduce(@member_keys, {%{}, errors}, fn key, {acc, errs} ->
        if Map.has_key?(item, key) do
          case normalize_member_field(key, item[key]) do
            {:ok, value} -> {Map.put(acc, String.to_existing_atom(key), value), errs}
            {:error, message} -> {acc, errs ++ [{:"#{prefix}#{key}", message}]}
          end
        else
          {acc, errs}
        end
      end)

    if errors == [], do: {:ok, Map.put(member, :subject, subject)}, else: {:error, errors}
  end

  # `prefix` is set by the callers in this module, never by a client.
  @sobelow_skip ["DOS.BinToAtom"]
  defp parse_member(_item, prefix),
    do: {:error, [{:"#{String.trim_trailing(prefix, ".")}", "must be an object"}]}

  defp normalize_member_field("role", role) when role in ["admin", "member"], do: {:ok, role}
  defp normalize_member_field("role", _), do: {:error, "must be admin or member"}
  defp normalize_member_field("send_blocked", v) when is_boolean(v), do: {:ok, v}
  defp normalize_member_field("send_blocked", _), do: {:error, "must be a boolean"}

  defp normalize_member_field("display_name", v),
    do: Accounts.validate_profile_field(:display_name, v)

  defp normalize_member_field("avatar_url", v),
    do: Accounts.validate_profile_field(:avatar_url, v)

  @doc """
  Validates the body of the admin member PUT against the room's kind. Returns the member
  input (a map with `:subject` and only the given fields), or `{:error, changeset}`.
  """
  def normalize_member_params(kind, %{} = params) do
    with {:ok, member} <- parse_member(params, "") |> to_result(),
         :ok <- check_member_roles(kind, [member]) |> rename_role_error() do
      {:ok, member}
    end
  end

  defp to_result({:ok, _} = ok), do: ok
  defp to_result({:error, errors}), do: {:error, errors_changeset(errors)}

  defp rename_role_error({:error, %Ecto.Changeset{} = changeset}) do
    errors =
      changeset |> changeset_errors() |> Enum.map(fn {_field, message} -> {:role, message} end)

    {:error, errors_changeset(errors)}
  end

  defp rename_role_error(:ok), do: :ok

  @doc "Validates the optional reason of an admin member removal (1 to 64 characters)."
  def normalize_removal_reason(nil), do: {:ok, nil}

  def normalize_removal_reason(reason) when is_binary(reason) do
    if String.length(reason) in 1..64,
      do: {:ok, reason},
      else: {:error, errors_changeset([{:reason, "must be 1 to 64 characters"}])}
  end

  def normalize_removal_reason(_), do: {:error, errors_changeset([{:reason, "must be a string"}])}

  defp add_error_if(errors, true, field, message), do: errors ++ [{field, message}]
  defp add_error_if(errors, false, _field, _message), do: errors

  defp invalid(field, message), do: {:error, errors_changeset([{field, message}])}

  defp errors_changeset(errors) do
    Enum.reduce(errors, Ecto.Changeset.change({%{}, %{}}), fn {field, message}, changeset ->
      Ecto.Changeset.add_error(changeset, field, message)
    end)
  end

  defp changeset_errors(changeset) do
    Enum.flat_map(changeset.errors, fn {field, {message, opts}} ->
      message =
        Regex.replace(~r"%{(\w+)}", message, fn _, key ->
          opts |> Enum.find_value(key, fn {k, v} -> if to_string(k) == key, do: to_string(v) end)
        end)

      [{field, message}]
    end)
  end

  def create_room(attrs, members, opts \\ []) when is_list(members) do
    with :ok <- validate_member_count(attrs, members) do
      Repo.transaction(fn ->
        insert_opts =
          if Keyword.get(opts, :ignore_conflict, false),
            do: [on_conflict: :nothing, conflict_target: :external_key],
            else: []

        case %Room{} |> Room.changeset(stringify_keys(attrs)) |> Repo.insert(insert_opts) do
          {:ok, room} ->
            # With `ignore_conflict`, a lost race inserts nothing and the room's id is not stored.
            if not Repo.exists?(from r in Room, where: r.id == ^room.id),
              do: Repo.rollback(:exists)

            Enum.each(members, fn m ->
              case insert_member!(room, m) do
                {:ok, _} -> :ok
                {:error, cs} -> Repo.rollback(cs)
              end
            end)

            user_ids = Enum.map(members, &(&1[:user_id] || &1["user_id"]))
            {:ok, _} = Sync.append_many(Repo, user_ids, room.id, "membership.joined")

            Repo.preload(room, :members)

          {:error, cs} ->
            Repo.rollback(cs)
        end
      end)
      |> tap(fn
        {:ok, room} -> broadcast_inbox_for_room(room.id, "room.created")
        _ -> :ok
      end)
    end
  end

  def get_room(id), do: Repo.get(Room, id) |> maybe_preload()
  def get_room_by_external_key(key), do: Repo.get_by(Room, external_key: key) |> maybe_preload()

  @doc "Resolve by UUID id or external_key (e.g. pair-*, dm-*)."
  def resolve_room(id_or_key) when is_binary(id_or_key) do
    # Repo.get(:binary_id, "dm-…") raises CastError — never try UUID dump for keys.
    case Ecto.UUID.cast(id_or_key) do
      {:ok, _} -> get_room(id_or_key) || get_room_by_external_key(id_or_key)
      :error -> get_room_by_external_key(id_or_key)
    end
  end

  def resolve_room(_), do: nil

  def member?(room_id, user_id) do
    Repo.exists?(
      from m in RoomMember,
        where: m.room_id == ^room_id and m.user_id == ^user_id and is_nil(m.left_sequence)
    )
  end

  def get_member(room_id, user_id) do
    Repo.one(
      from m in RoomMember,
        where: m.room_id == ^room_id and m.user_id == ^user_id and is_nil(m.left_sequence)
    )
  end

  def message_sequence(message_id) do
    case Repo.get(Message, message_id) do
      %Message{sequence: sequence} -> sequence || 0
      nil -> 0
    end
  end

  def get_reportable_message(message_id, user_id) do
    with {:ok, id} <- Ecto.UUID.cast(message_id),
         %Message{} = message <-
           Repo.one(
             from message in Message,
               join: member in RoomMember,
               on:
                 member.room_id == message.room_id and member.user_id == ^user_id and
                   is_nil(member.left_sequence),
               left_join: hide in MessageHide,
               on: hide.message_id == message.id and hide.user_id == ^user_id,
               where:
                 message.id == ^id and is_nil(message.deleted_at) and is_nil(hide.id) and
                   message.sequence >= member.history_start_sequence and
                   (is_nil(member.left_sequence) or message.sequence <= member.left_sequence)
           ) do
      {:ok, message}
    else
      _ -> {:error, :not_found}
    end
  end

  def add_member(%Room{kind: "group"} = room, attrs) do
    add_membership_epoch(room, attrs, require_group: true)
    |> tap(fn
      {:ok, member} ->
        broadcast(room.id, "member.added", member_payload(member))
        broadcast_inbox_update(member.user_id, room.id, "member.added")

      _ ->
        :ok
    end)
  end

  def add_member(%Room{}, _attrs), do: {:error, :not_group}

  @doc """
  Adds a member to a room, or changes an existing member. `attrs` carries `:user_id` and any of
  `:role`, `:send_blocked`, `:display_name` and `:avatar_url`: a key that is absent keeps the
  stored value, and a `nil` display field clears it.
  """
  def ensure_member(%Room{} = room, attrs) do
    with {:ok, member, _status} <- put_member(room, attrs), do: {:ok, member}
  end

  @doc "Like `ensure_member/2`, and says whether the member was `:added` or `:updated`."
  def put_member(%Room{} = room, attrs) do
    user_id = fetch_attr(attrs, :user_id)

    case get_member(room.id, user_id) do
      %RoomMember{} = member -> update_member(room, member, attrs)
      nil -> add_new_member(room, user_id, attrs)
    end
  end

  defp fetch_attr(attrs, key, default \\ nil) do
    case Map.fetch(attrs, key) do
      {:ok, value} -> value
      :error -> Map.get(attrs, Atom.to_string(key), default)
    end
  end

  defp has_attr?(attrs, key),
    do: Map.has_key?(attrs, key) or Map.has_key?(attrs, Atom.to_string(key))

  defp valid_role?(room, role), do: role in (room.kind |> Policy.profile() |> Map.keys())

  defp role_error(room),
    do: {:error, errors_changeset([{:role, "is not available in a #{room.kind} room"}])}

  defp profile_value(attrs, key, current) do
    if has_attr?(attrs, key), do: blank_to_nil(fetch_attr(attrs, key)), else: current
  end

  defp blank_to_nil(v) when is_binary(v) do
    case String.trim(v) do
      "" -> nil
      s -> s
    end
  end

  defp blank_to_nil(_), do: nil

  defp add_new_member(room, user_id, attrs) do
    role = fetch_attr(attrs, :role, "member")

    cond do
      room.kind == "direct" and is_nil(latest_membership(room.id, user_id)) ->
        {:error, :direct_members_fixed}

      not valid_role?(room, role) ->
        role_error(room)

      true ->
        user = Accounts.get_user(user_id)

        member_attrs = %{
          user_id: user_id,
          role: role,
          send_blocked: fetch_attr(attrs, :send_blocked, false),
          display_name: profile_value(attrs, :display_name, user && user.display_name),
          avatar_url: profile_value(attrs, :avatar_url, user && user.avatar_url)
        }

        case add_membership_epoch(room, member_attrs, actor_id: Accounts.system_user_id()) do
          {:ok, member} ->
            broadcast(room.id, "member.added", member_payload(member))
            broadcast_inbox_update(member.user_id, room.id, "member.added")
            {:ok, member, :added}

          {:error, :too_many_members} ->
            {:error, :member_limit}

          {:error, :already_member} ->
            put_member(room, attrs)

          {:error, _} = error ->
            error
        end
    end
  end

  defp update_member(room, member, attrs) do
    role = fetch_attr(attrs, :role, member.role)
    blocked = fetch_attr(attrs, :send_blocked, member.send_blocked)

    if valid_role?(room, role) and is_boolean(blocked) do
      do_update_member(room, member, attrs, role, blocked)
    else
      role_error(room)
    end
  end

  defp do_update_member(room, member, attrs, role, blocked) do
    flags =
      [role: role != member.role, send_blocked: blocked != member.send_blocked]
      |> Enum.filter(&elem(&1, 1))
      |> Enum.map(&Atom.to_string(elem(&1, 0)))

    profile =
      %{}
      |> maybe_put_profile(
        :display_name,
        member.display_name,
        profile_value(attrs, :display_name, member.display_name)
      )
      |> maybe_put_profile(
        :avatar_url,
        member.avatar_url,
        profile_value(attrs, :avatar_url, member.avatar_url)
      )

    if flags == [] and map_size(profile) == 0 do
      {:ok, member, :updated}
    else
      result =
        Repo.transaction(fn ->
          locked = Repo.one!(from r in Room, where: r.id == ^room.id, lock: "FOR UPDATE")

          active =
            from(m in RoomMember,
              where: m.room_id == ^room.id and is_nil(m.left_sequence),
              lock: "FOR UPDATE"
            )
            |> Repo.all()

          current = Enum.find(active, &(&1.id == member.id)) || Repo.rollback(:not_found)

          sole_admin? = current.role == "admin" and Enum.count(active, &(&1.role == "admin")) == 1
          if sole_admin? and role != "admin", do: Repo.rollback(:last_admin)

          {current, locked} =
            if flags == [] do
              {current, locked}
            else
              {:ok, ledger} =
                Ledger.allocate(
                  Repo,
                  locked,
                  Ledger.fingerprint(%{
                    user_id: current.user_id,
                    role: role,
                    send_blocked: blocked
                  })
                )

              updated =
                current
                |> RoomMember.changeset(%{role: role, send_blocked: blocked})
                |> Repo.update!()

              {:ok, _} =
                insert_member_event(
                  ledger,
                  "membership.updated",
                  member_payload(updated) |> Map.put(:changed, flags)
                )

              {:ok, _} = Sync.append(Repo, updated.user_id, room.id, "membership.updated")
              {updated, ledger.room}
            end

          current =
            if map_size(profile) == 0 do
              current
            else
              {:ok, ledger} = Ledger.allocate(Repo, locked, Ledger.fingerprint(profile))
              updated = current |> RoomMember.changeset(profile) |> Repo.update!()

              {:ok, _} =
                insert_member_event(ledger, "membership.profile_updated", member_payload(updated))

              updated
            end

          {:ok, _} = Sync.append_many(Repo, Enum.map(active, & &1.user_id), room.id, "room.head")
          {:ok, _job} = Ledger.enqueue_dispatch(Repo, room.id)
          current
        end)

      case result do
        {:ok, updated} ->
          Ledger.dispatch(room.id)

          if flags != [],
            do: broadcast_inbox_update(updated.user_id, room.id, "membership.updated")

          {:ok, updated, :updated}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp insert_member_event(ledger, type, payload) do
    Ledger.insert_event(Repo, %{
      room_id: ledger.room.id,
      sequence: ledger.sequence,
      type: type,
      actor_id: Accounts.system_user_id(),
      payload: payload
    })
  end

  defp maybe_put_profile(acc, _key, same, same), do: acc
  defp maybe_put_profile(acc, key, _cur, next), do: Map.put(acc, key, next)

  def remove_member(room_id, actor_id, target_user_id) do
    result =
      Repo.transaction(fn ->
        room = Repo.one(from r in Room, where: r.id == ^room_id, lock: "FOR UPDATE")

        if is_nil(room), do: Repo.rollback(:not_found)
        if room.kind != "group", do: Repo.rollback(:not_group)

        members =
          RoomMember
          |> where([member], member.room_id == ^room_id and is_nil(member.left_sequence))
          |> lock("FOR UPDATE")
          |> Repo.all()

        actor = Enum.find(members, &(&1.user_id == actor_id))
        target = Enum.find(members, &(&1.user_id == target_user_id))

        if is_nil(target), do: Repo.rollback(:not_found)

        action = if actor_id == target_user_id, do: :leave, else: :remove_member

        case Policy.authorize(room, actor, action) do
          :ok -> :ok
          {:error, reason} -> Repo.rollback(reason)
        end

        cond do
          target.role == "admin" and Enum.count(members, &(&1.role == "admin")) == 1 ->
            Repo.rollback(:last_admin)

          true ->
            {:ok, ledger} =
              Ledger.allocate(
                Repo,
                room,
                Ledger.fingerprint(%{actor_id: actor_id, target_user_id: target_user_id})
              )

            member =
              target
              |> RoomMember.changeset(%{left_sequence: ledger.sequence})
              |> Repo.update!()

            remaining_member_ids =
              members
              |> Enum.reject(&(&1.user_id == member.user_id))
              |> Enum.map(& &1.user_id)

            {:ok, _event} =
              Ledger.insert_event(Repo, %{
                room_id: room.id,
                sequence: ledger.sequence,
                type: "membership.left",
                actor_id: actor_id,
                payload: member_payload(member)
              })

            {:ok, _} =
              Sync.append(
                Repo,
                member.user_id,
                room.id,
                "membership.left",
                %{"removed" => true, "generation" => member.generation}
              )

            {:ok, _} = Sync.append_many(Repo, remaining_member_ids, room.id, "room.head")
            {:ok, _job} = Ledger.enqueue_dispatch(Repo, room.id)

            member
        end
      end)

    case result do
      {:ok, member} ->
        Ledger.dispatch(room_id)

        broadcast(room_id, "member.removed", %{
          room_id: room_id,
          user_id: member.user_id,
          actor_id: actor_id
        })

        {:ok, member}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc """
  Removes a member on behalf of the admin API. A direct room's members are fixed, and the
  sole admin of a group stays. It does not disconnect the user's devices: only the room's
  channel stops. Returns `{:ok, :removed | :already_absent}`.
  """
  def remove_member_by_admin(room_id, user_id, reason) do
    result =
      Repo.transaction(fn ->
        room = Repo.one(from r in Room, where: r.id == ^room_id, lock: "FOR UPDATE")

        cond do
          is_nil(room) ->
            Repo.rollback(:room_not_found)

          room.kind == "direct" ->
            Repo.rollback(:direct_members_fixed)

          true ->
            remove_locked_member(room, user_id, reason)
        end
      end)

    case result do
      {:ok, :already_absent} ->
        {:ok, :already_absent}

      {:ok, {:removed, member}} ->
        Ledger.dispatch(room_id)

        broadcast(room_id, "member.removed", %{
          room_id: room_id,
          user_id: member.user_id,
          actor_id: nil,
          reason: reason
        })

        {:ok, :removed}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remove_locked_member(room, user_id, reason) do
    members =
      RoomMember
      |> where([m], m.room_id == ^room.id and is_nil(m.left_sequence))
      |> lock("FOR UPDATE")
      |> Repo.all()

    case Enum.find(members, &(&1.user_id == user_id)) do
      nil ->
        :already_absent

      %RoomMember{} = target ->
        if target.role == "admin" and Enum.count(members, &(&1.role == "admin")) == 1,
          do: Repo.rollback(:last_admin)

        {:ok, ledger} =
          Ledger.allocate(Repo, room, Ledger.fingerprint(%{user_id: user_id, reason: reason}))

        member =
          target |> RoomMember.changeset(%{left_sequence: ledger.sequence}) |> Repo.update!()

        {:ok, _event} =
          insert_member_event(ledger, "membership.revoked", %{
            room_id: room.id,
            user_id: member.user_id,
            generation: member.generation,
            reason: reason
          })

        {:ok, _} =
          Sync.append(Repo, member.user_id, room.id, "membership.left", %{
            "removed" => true,
            "generation" => member.generation,
            "reason" => reason
          })

        remaining = for m <- members, m.user_id != member.user_id, do: m.user_id
        {:ok, _} = Sync.append_many(Repo, remaining, room.id, "room.head")
        {:ok, _job} = Ledger.enqueue_dispatch(Repo, room.id)
        {:removed, member}
    end
  end

  def list_inbox(user_id) do
    from(r in Room,
      join: m in RoomMember,
      on: m.room_id == r.id and is_nil(m.left_sequence),
      where: m.user_id == ^user_id and is_nil(m.hidden_at) and is_nil(m.archived_at),
      # Don't reuse join `m` for preload — that only returns the viewer's row.
      preload: [:members],
      select: %{room: r, membership: m}
    )
    |> Repo.all()
    |> sort_inbox_by_visible_activity()
  end

  def list_archived(user_id) do
    from(r in Room,
      join: m in RoomMember,
      on: m.room_id == r.id and is_nil(m.left_sequence),
      where: m.user_id == ^user_id and is_nil(m.hidden_at) and not is_nil(m.archived_at),
      preload: [:members],
      select: %{room: r, membership: m}
    )
    |> Repo.all()
    |> sort_inbox_by_visible_activity()
  end

  defp sort_inbox_by_visible_activity(rows) do
    rows
    |> attach_visible_activity()
    |> Enum.sort_by(fn %{room: room, visible_last_message: message} ->
      timestamp =
        case message do
          %{inserted_at: %DateTime{} = inserted_at} -> DateTime.to_unix(inserted_at, :microsecond)
          _ -> 0
        end

      {-timestamp, room.id}
    end)
  end

  @doc """
  Adds `:visible_last_message` and `:visible_unread_count` to inbox rows
  (`%{room:, membership:}`) in two queries for any number of rooms, using the same visibility
  rules as `room_visible_messages/3`. `inbox_json/1` uses them when present.
  """
  def attach_visible_activity([]), do: []

  def attach_visible_activity(rows) do
    member_ids = Enum.map(rows, & &1.membership.id)

    latest =
      from(message in Message,
        left_join: hide in MessageHide,
        on: hide.message_id == message.id and hide.user_id == parent_as(:member).user_id,
        where: message.room_id == parent_as(:member).room_id,
        order_by: [desc: message.sequence],
        limit: 1,
        select: %{id: message.id}
      )
      |> visible_to_parent_member()

    unread =
      from(message in Message,
        left_join: hide in MessageHide,
        on: hide.message_id == message.id and hide.user_id == parent_as(:member).user_id,
        where:
          message.room_id == parent_as(:member).room_id and
            message.sequence > coalesce(parent_as(:member).last_read_sequence, 0) and
            message.sender_id != parent_as(:member).user_id and message.silent == false,
        select: %{count: count(message.id)}
      )
      |> visible_to_parent_member()

    activity =
      from(member in RoomMember,
        as: :member,
        where: member.id in ^member_ids,
        left_lateral_join: last_row in subquery(latest),
        on: true,
        left_lateral_join: unread_row in subquery(unread),
        on: true,
        select: {member.id, last_row.id, unread_row.count}
      )
      |> Repo.all()
      |> Map.new(fn {member_id, message_id, count} -> {member_id, {message_id, count || 0}} end)

    messages =
      case activity |> Map.values() |> Enum.map(&elem(&1, 0)) |> Enum.reject(&is_nil/1) do
        [] ->
          %{}

        ids ->
          from(message in Message, where: message.id in ^ids)
          |> Repo.all()
          |> Map.new(&{&1.id, &1})
      end

    Enum.map(rows, fn %{membership: membership} = row ->
      {message_id, count} = Map.get(activity, membership.id, {nil, 0})

      row
      |> Map.put(:visible_last_message, message_id && Map.get(messages, message_id))
      |> Map.put(:visible_unread_count, count)
    end)
  end

  # Same rules as room_visible_messages/3, read from the lateral join's `:member` row.
  defp visible_to_parent_member(query) do
    where(
      query,
      [message, hide],
      is_nil(message.deleted_at) and is_nil(hide.id) and
        message.sequence >= parent_as(:member).history_start_sequence and
        (is_nil(parent_as(:member).left_sequence) or
           message.sequence <= parent_as(:member).left_sequence)
    )
  end

  @doc """
  Archive / unarchive chat for this user only (WA Archive).
  This is a per-member inbox preference. It does not change the room or the other
  members' inboxes. Authorized with the `archive` action, outside the room lock.
  """
  def set_archived(room_id, user_id, archived) when is_boolean(archived) do
    with {:ok, room, member} <- preference_context(room_id, user_id, :archive) do
      attrs =
        if archived do
          %{archived_at: member.archived_at || DateTime.utc_now()}
        else
          %{archived_at: nil}
        end

      Repo.transaction(fn ->
        updated = member |> RoomMember.changeset(attrs) |> Repo.update!()
        {:ok, _} = Sync.append(Repo, user_id, room.id, "archive.updated")
        updated
      end)
      |> tap(fn
        {:ok, _} -> broadcast_inbox_update(user_id, room.id, "archive.updated")
        _ -> :ok
      end)
    end
  end

  @doc """
  Hide chat from this user's inbox only (WA Delete chat). Authorized with the
  `hide_room` action, outside the room lock.
  """
  def hide_room(room_id, user_id) do
    with {:ok, room, member} <- preference_context(room_id, user_id, :hide_room) do
      Repo.transaction(fn ->
        updated =
          member
          |> RoomMember.changeset(%{hidden_at: DateTime.utc_now(), archived_at: nil})
          |> Repo.update!()

        {:ok, _} =
          Sync.append(Repo, user_id, room.id, "room.hidden", %{"removed" => true})

        updated
      end)
      |> tap(fn
        {:ok, _} -> broadcast_inbox_update(user_id, room.id, "room.hidden")
        _ -> :ok
      end)
    end
  end

  # Resolves the room and the caller's active membership, then asks Policy about a
  # preference action. These change only the caller's own member row, so they run
  # without the room lock.
  defp preference_context(room_id, user_id, action) do
    with %Room{} = room <- resolve_room(room_id) || {:error, :not_found},
         %RoomMember{} = member <- get_member(room.id, user_id) || {:error, :forbidden},
         :ok <- Policy.authorize(room, member, action) do
      {:ok, room, member}
    end
  end

  ## Messages

  def send_message(room_id, sender_id, attrs) do
    with %Room{} = room <- get_room(room_id) || :not_found,
         %RoomMember{} <- get_member(room.id, sender_id) || :forbidden,
         :ok <- check_public_message_attrs(attrs),
         :ok <- validate_reply(room.id, attrs) do
      with {:ok, message, _status} <-
             do_send(room, sender_id, attrs, managed: false, notify: true),
           do: {:ok, message}
    else
      :not_found -> {:error, :not_found}
      :forbidden -> {:error, :forbidden}
      {:error, _} = err -> err
      other -> {:error, other}
    end
  end

  @doc """
  Posts a message on behalf of the host (the admin API). It skips `Policy.authorize`, so a
  frozen room and `send_blocked` do not stop it.

  A `system` message is sent by the system user. A `text` or `custom` message is sent by
  `sender_id`, who must be an active, unsuspended member of the room. Returns
  `{:ok, message, :created | :replayed}`.
  """
  def send_server_message(%Room{} = room, sender_id, attrs) do
    type = attrs[:type] || attrs["type"] || "system"

    sender_id = if type == "system", do: Accounts.system_user_id(), else: sender_id

    with :ok <- check_server_sender(room, type, sender_id) do
      do_send(room, sender_id, attrs,
        managed: true,
        authorize: false,
        notify: (attrs[:silent] || attrs["silent"]) != true
      )
    end
  end

  defp check_server_sender(_room, "system", _sender_id), do: :ok

  defp check_server_sender(room, _type, sender_id) do
    cond do
      Accounts.suspended?(sender_id) -> {:error, :user_suspended}
      is_nil(get_member(room.id, sender_id)) -> {:error, :sender_not_member}
      true -> :ok
    end
  end

  def notification_payload(%{
        "message_id" => message_id,
        "recipient_id" => recipient_id
      }) do
    with %Message{deleted_at: nil, silent: false} = message <- Repo.get(Message, message_id),
         %Room{} = room <- get_room(message.room_id),
         %RoomMember{notifications_muted: false, unread_count: unread_count}
         when unread_count > 0 <- get_member(room.id, recipient_id),
         false <- message_read?(message, recipient_id) do
      notification = %Push.Notification{
        recipient_id: recipient_id,
        room_id: room.id,
        message_id: message.id,
        title: "New message",
        body: "",
        data: %{"room_id" => room.id, "message_id" => message.id, "kind" => room.kind},
        collapse_key: room.id,
        idempotency_key: notification_event_key(message.id, recipient_id)
      }

      {:ok, %{notification: notification, send_push: recipient_allows_push?(recipient_id)}}
    else
      nil -> {:cancel, :stale_or_ineligible}
      %Message{} -> {:cancel, :stale_or_ineligible}
      %RoomMember{} -> {:cancel, :stale_or_ineligible}
      true -> {:cancel, :stale_or_ineligible}
      _ -> {:cancel, :stale_or_ineligible}
    end
  end

  def notification_payload(_args), do: {:cancel, :invalid_args}

  def notification_event_key(message_id, recipient_id),
    do: "chat-message:v1:#{message_id}:#{recipient_id}"

  @doc "Apply the `send` permission to another room-scoped event (an upload, an attach)."
  def authorize_send(%Room{} = room, sender_id), do: authorize_action(room, sender_id, :send)

  @doc "Apply the `delete_own` permission and window, then the ownership and managed-message rules."
  def authorize_message_deletion(%Message{} = message, %Room{} = room, user_id) do
    with :ok <-
           authorize_action(room, user_id, :delete_own, %{
             age_seconds: message_age_seconds(message)
           }),
         do: deletable?(message, user_id)
  end

  defp check_public_message_attrs(attrs) when is_map(attrs) do
    type = attrs[:type] || attrs["type"] || "text"
    custom = attrs[:custom] || attrs["custom"] || %{}
    silent = attrs[:silent] || attrs["silent"] || false

    if is_map(custom) do
      if type == "system" or silent == true do
        {:error, :managed_message}
      else
        :ok
      end
    else
      {:error, :invalid_payload}
    end
  end

  defp check_public_message_attrs(_attrs), do: {:error, :invalid_payload}

  defp validate_reply(room_id, attrs) do
    case attrs[:reply_to_id] || attrs["reply_to_id"] do
      nil ->
        :ok

      reply_to_id when is_binary(reply_to_id) ->
        with {:ok, id} <- Ecto.UUID.cast(reply_to_id),
             %Message{deleted_at: nil} <- Repo.get_by(Message, id: id, room_id: room_id) do
          :ok
        else
          _ -> {:error, :invalid_reply}
        end

      _ ->
        {:error, :invalid_reply}
    end
  end

  def edit_message(message_id, user_id, expected_room_id, body) do
    with {:ok, message, _room} <- mutation_context(message_id, user_id, expected_room_id) do
      edit_message(message_id, user_id, expected_room_id, body, message.revision, nil)
    end
  end

  def edit_message(
        message_id,
        user_id,
        expected_room_id,
        body,
        expected_revision,
        operation_id
      ) do
    request = %{
      message_id: message_id,
      body: body,
      expected_revision: expected_revision
    }

    with {:ok, message, room} <- mutation_context(message_id, user_id, expected_room_id) do
      result =
        Repo.transaction(fn ->
          with {:ok, ledger} <-
                 Ledger.prepare(
                   Repo,
                   room.id,
                   user_id,
                   operation_id,
                   "message.edit",
                   request
                 ) do
            if ledger.replay do
              {replay_message!(ledger.replay), true}
            else
              current =
                Repo.one!(from item in Message, where: item.id == ^message.id, lock: "FOR UPDATE")

              case editable?(current, ledger.room, user_id) do
                :ok -> :ok
                {:error, reason} -> Repo.rollback(reason)
              end

              if current.revision != expected_revision do
                Repo.rollback({:stale_revision, current.revision})
              end

              updated =
                current
                |> Message.changeset(%{
                  body: body,
                  edited_at: DateTime.utc_now(),
                  revision: current.revision + 1,
                  last_event_sequence: ledger.sequence
                })
                |> Repo.update!()

              event =
                insert_event!(
                  ledger,
                  "message.edited",
                  user_id,
                  updated,
                  message_event_payload(updated)
                )

              redact_earlier_events!(updated, ledger.sequence)
              refresh_room_preview!(room.id)
              append_room_sync!(room.id, "room.head")
              record_operation!(operation_id, "message.edit", user_id, updated, ledger, event)
              enqueue_dispatch!(room.id)
              {updated, false}
            end
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      finish_message_mutation(result, room.id, "message.updated")
    end
  end

  def delete_message(message_id, user_id, expected_room_id) do
    with {:ok, message, _room} <- mutation_context(message_id, user_id, expected_room_id) do
      delete_message(message_id, user_id, expected_room_id, message.revision, nil)
    end
  end

  def delete_message(message_id, user_id, expected_room_id, expected_revision, operation_id) do
    request = %{message_id: message_id, expected_revision: expected_revision}

    with {:ok, message, room} <- mutation_context(message_id, user_id, expected_room_id) do
      result =
        Repo.transaction(fn ->
          with {:ok, ledger} <-
                 Ledger.prepare(
                   Repo,
                   room.id,
                   user_id,
                   operation_id,
                   "message.delete",
                   request
                 ) do
            if ledger.replay do
              {replay_message!(ledger.replay), true}
            else
              current =
                Repo.one!(from item in Message, where: item.id == ^message.id, lock: "FOR UPDATE")

              case authorize_message_deletion(current, ledger.room, user_id) do
                :ok -> :ok
                {:error, reason} -> Repo.rollback(reason)
              end

              if current.revision != expected_revision do
                Repo.rollback({:stale_revision, current.revision})
              end

              now = DateTime.utc_now()

              updated =
                current
                |> Message.changeset(%{
                  deleted_at: now,
                  body: nil,
                  custom: %{},
                  revision: current.revision + 1,
                  last_event_sequence: ledger.sequence
                })
                |> Repo.update!()

              from(reaction in Reaction, where: reaction.message_id == ^updated.id)
              |> Repo.delete_all()

              payload = %{
                id: updated.id,
                room_id: updated.room_id,
                sequence: updated.sequence,
                revision: updated.revision,
                last_event_sequence: updated.last_event_sequence,
                deleted_at: updated.deleted_at
              }

              event = insert_event!(ledger, "message.deleted", user_id, updated, payload)
              redact_earlier_events!(updated, ledger.sequence)
              refresh_room_preview!(room.id)
              refresh_unread_counts!(room.id)
              append_room_sync!(room.id, "room.head")
              record_operation!(operation_id, "message.delete", user_id, updated, ledger, event)
              enqueue_dispatch!(room.id)
              {updated, false}
            end
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      finish_message_mutation(result, room.id, "message.deleted")
    end
  end

  def set_notifications_muted(room_id, user_id, muted) when is_boolean(muted) do
    with {:ok, room, member} <- preference_context(room_id, user_id, :mute) do
      Repo.transaction(fn ->
        updated =
          member
          |> RoomMember.changeset(%{notifications_muted: muted})
          |> Repo.update!()

        {:ok, _} = Sync.append(Repo, user_id, room.id, "mute.updated")
        updated
      end)
      |> tap(fn
        {:ok, _} -> broadcast_inbox_update(user_id, room.id, "mute.updated")
        _ -> :ok
      end)
    end
  end

  def hide_message(message_id, user_id, expected_room_id) do
    with {:ok, message, room} <- mutation_context(message_id, user_id, expected_room_id) do
      %MessageHide{}
      |> then(fn hide ->
        Repo.transaction(fn ->
          locked = Repo.one!(from r in Room, where: r.id == ^room.id, lock: "FOR UPDATE")

          case authorize_locked(Repo, locked, user_id, :hide_message) do
            :ok -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end

          case hideable?(Repo.get!(Message, message_id)) do
            :ok -> :ok
            {:error, reason} -> Repo.rollback(reason)
          end

          result =
            hide
            |> MessageHide.changeset(%{message_id: message_id, user_id: user_id})
            |> Repo.insert!(on_conflict: :nothing)

          {:ok, _} = Sync.append(Repo, user_id, room.id, "message.hidden")
          result
        end)
      end)
      |> case do
        {:ok, hide} ->
          broadcast_inbox_update(user_id, message.room_id, "message.hidden")
          {:ok, hide}

        {:error, _} = err ->
          err
      end
    end
  end

  def search_messages_v1(room_id, user_id, opts) do
    with %Room{} <- Repo.get(Room, room_id) || :not_found,
         %RoomMember{} = membership <- Ledger.membership_epoch(room_id, user_id) || :forbidden,
         {:ok, cursor} <- decode_search_cursor(opts[:cursor], room_id, user_id),
         {:ok, author_id} <- optional_search_uuid(opts[:author_id]),
         {:ok, from_at} <- optional_datetime(opts[:from]),
         {:ok, to_at} <- optional_datetime(opts[:to]),
         :ok <- validate_search_type(opts[:type]) do
      limit = opts |> Keyword.get(:limit, 25) |> max(1) |> min(50)

      query =
        room_visible_messages(room_id, user_id, membership)
        |> where([message, _hide], message.sequence >= ^membership.history_start_sequence)
        |> search_epoch_ceiling(membership.left_sequence)
        |> search_text(opts[:query])
        |> search_author(author_id)
        |> search_date(:from, from_at)
        |> search_date(:to, to_at)
        |> search_type(opts[:type])
        |> search_before(cursor)
        |> order_by([message, _hide], desc: message.sequence)
        |> limit(^(limit + 1))
        |> preload([message, _hide], [:reactions, :receipts])

      rows = Repo.all(query)
      messages = Enum.take(rows, limit)
      has_more = length(rows) > limit

      with {:ok, context} <- search_context(room_id, user_id, opts[:around_message_id]) do
        {:ok,
         %{
           data: messages,
           has_more: has_more,
           next_cursor:
             if(has_more,
               do: encode_search_cursor(room_id, user_id, List.last(messages).sequence),
               else: nil
             ),
           context: context
         }}
      end
    else
      :not_found -> {:error, :not_found}
      :forbidden -> {:error, :forbidden}
      {:error, _reason} = error -> error
    end
  end

  defp search_epoch_ceiling(query, nil), do: query

  defp search_epoch_ceiling(query, ceiling),
    do: where(query, [message, _hide], message.sequence <= ^ceiling)

  defp search_text(query, value) when is_binary(value) and value != "" do
    like = "%#{escape_like(value)}%"
    where(query, [message, _hide], fragment("? ILIKE ? ESCAPE '!'", message.body, ^like))
  end

  defp search_text(query, _value), do: query

  defp search_author(query, nil), do: query

  defp search_author(query, author_id),
    do: where(query, [message, _hide], message.sender_id == ^author_id)

  defp search_date(query, _direction, nil), do: query

  defp search_date(query, :from, datetime),
    do: where(query, [message, _hide], message.inserted_at >= ^datetime)

  defp search_date(query, :to, datetime),
    do: where(query, [message, _hide], message.inserted_at <= ^datetime)

  defp search_type(query, nil), do: query
  defp search_type(query, type), do: where(query, [message, _hide], message.type == ^type)

  defp search_before(query, nil), do: query

  defp search_before(query, sequence),
    do: where(query, [message, _hide], message.sequence < ^sequence)

  defp search_context(_room_id, _user_id, nil), do: {:ok, nil}

  defp search_context(room_id, user_id, message_id) do
    with {:ok, id} <- Ecto.UUID.cast(message_id),
         %Message{room_id: ^room_id, sequence: sequence} <- Repo.get(Message, id),
         {:ok, page} <- Ledger.history(room_id, user_id, around: sequence, limit: 21) do
      {:ok, Enum.map(page.data, &message_json/1)}
    else
      _ -> {:error, :invalid_around_message}
    end
  end

  defp optional_search_uuid(nil), do: {:ok, nil}

  defp optional_search_uuid(value) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_filter}
    end
  end

  defp optional_datetime(nil), do: {:ok, nil}

  defp optional_datetime(value) when is_binary(value) do
    case DateTime.from_iso8601(value) do
      {:ok, datetime, _offset} -> {:ok, datetime}
      _ -> {:error, :invalid_filter}
    end
  end

  defp optional_datetime(_value), do: {:error, :invalid_filter}

  defp validate_search_type(nil), do: :ok
  defp validate_search_type(type) when is_binary(type) and byte_size(type) in 1..50, do: :ok
  defp validate_search_type(_type), do: {:error, :invalid_filter}

  defp encode_search_cursor(room_id, user_id, sequence) do
    Phoenix.Token.sign(
      NaradaWeb.Endpoint,
      @search_cursor_salt,
      {room_id, user_id, sequence}
    )
  end

  defp decode_search_cursor(nil, _room_id, _user_id), do: {:ok, nil}

  defp decode_search_cursor(cursor, room_id, user_id) when is_binary(cursor) do
    case Phoenix.Token.verify(NaradaWeb.Endpoint, @search_cursor_salt, cursor,
           max_age: 24 * 60 * 60
         ) do
      {:ok, {^room_id, ^user_id, sequence}} when is_integer(sequence) and sequence > 0 ->
        {:ok, sequence}

      _ ->
        {:error, :invalid_cursor}
    end
  end

  defp decode_search_cursor(_cursor, _room_id, _user_id), do: {:error, :invalid_cursor}

  def set_reaction(message_id, user_id, emoji, present, expected_room_id, operation_id)
      when is_boolean(present) do
    with :ok <- Narada.Chat.ReactionPolicy.validate(emoji),
         {:ok, _message, room} <- mutation_context(message_id, user_id, expected_room_id) do
      request = %{message_id: message_id, emoji: emoji, present: present}

      result =
        Repo.transaction(fn ->
          with {:ok, state} <-
                 Ledger.inspect_operation(
                   Repo,
                   room.id,
                   user_id,
                   operation_id,
                   "reaction.set",
                   request
                 ) do
            cond do
              state.replay ->
                {reaction_result(state.replay.result), true}

              true ->
                case authorize_action(state.room, user_id, :react) do
                  :ok -> :ok
                  {:error, reason} -> Repo.rollback(reason)
                end

                message =
                  Repo.one!(
                    from item in Message, where: item.id == ^message_id, lock: "FOR UPDATE"
                  )

                case mutable_state?(message) do
                  :ok -> :ok
                  {:error, reason} -> Repo.rollback(reason)
                end

                {:ok, ledger} = Ledger.allocate(Repo, state.room, state.fingerprint)

                if reaction_present?(message_id, user_id, emoji) != present do
                  apply_reaction_state!(message_id, user_id, emoji, present)
                end

                updated =
                  message
                  |> Message.changeset(%{last_event_sequence: ledger.sequence})
                  |> Repo.update!()

                payload = %{
                  message_id: message_id,
                  user_id: user_id,
                  emoji: emoji,
                  op: if(present, do: "add", else: "remove"),
                  last_event_sequence: ledger.sequence
                }

                type = if(present, do: "reaction.added", else: "reaction.removed")

                {:ok, event} =
                  Ledger.insert_event(Repo, %{
                    room_id: room.id,
                    sequence: ledger.sequence,
                    type: type,
                    actor_id: user_id,
                    message_id: updated.id,
                    payload: payload
                  })

                record_operation!(
                  operation_id,
                  "reaction.set",
                  user_id,
                  updated,
                  ledger,
                  event,
                  %{
                    "present" => present
                  }
                )

                append_room_sync!(room.id, "room.head")
                enqueue_dispatch!(room.id)
                {if(present, do: :added, else: :removed), false}
            end
          else
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      case result do
        {:ok, {value, true}} -> {:ok, value}
        {:ok, {value, false}} -> Ledger.dispatch(room.id) && {:ok, value}
        {:error, reason} -> {:error, reason}
      end
    end
  end

  def set_reaction(_message_id, _user_id, _emoji, _present, _expected_room_id, _operation_id),
    do: {:error, :invalid_payload}

  def toggle_reaction(message_id, user_id, emoji, expected_room_id) do
    present = reaction_present?(message_id, user_id, emoji)
    set_reaction(message_id, user_id, emoji, not present, expected_room_id, nil)
  end

  def mark_delivered(message_id, user_id, expected_room_id \\ nil) do
    with %Message{} = message <- Repo.get(Message, message_id) || :not_found,
         true <- (is_nil(expected_room_id) or message.room_id == expected_room_id) || :forbidden,
         %RoomMember{} = member <- get_member(message.room_id, user_id) || :forbidden,
         true <- visible_to_member?(message, member) || :forbidden,
         {:ok, receipt} <- upsert_receipt(message_id, user_id, :delivered_at) do
      {:ok, receipt}
    else
      reason -> {:error, reason}
    end
  end

  def mark_read(message_id, user_id, expected_room_id \\ nil) do
    with %Message{} = message <- Repo.get(Message, message_id) || :not_found,
         true <- (is_nil(expected_room_id) or message.room_id == expected_room_id) || :forbidden,
         %RoomMember{} = visible_member <- get_member(message.room_id, user_id) || :forbidden,
         true <- visible_to_member?(message, visible_member) || :forbidden do
      result =
        Repo.transaction(fn ->
          Repo.one!(from room in Room, where: room.id == ^message.room_id, lock: "FOR UPDATE")

          member =
            Repo.one(
              from room_member in RoomMember,
                where:
                  room_member.room_id == ^message.room_id and room_member.user_id == ^user_id and
                    is_nil(room_member.left_sequence),
                lock: "FOR UPDATE"
            )

          if is_nil(member), do: Repo.rollback(:forbidden)
          if not visible_to_member?(message, member), do: Repo.rollback(:forbidden)

          cursor = max(member.last_read_sequence || 0, message.sequence || 0)

          unread_count =
            visible_unread_count(message.room_id, %{member | last_read_sequence: cursor})

          member
          |> RoomMember.changeset(%{last_read_sequence: cursor, unread_count: unread_count})
          |> Repo.update!()

          {:ok, _} = Sync.append(Repo, user_id, message.room_id, "read.updated")

          case upsert_receipt(message_id, user_id, :read_at) do
            {:ok, receipt} -> {receipt, cursor, unread_count}
            {:error, reason} -> Repo.rollback(reason)
          end
        end)

      with {:ok, {receipt, cursor, unread_count}} <- result do
        high_water_sequence = Repo.get!(Room, message.room_id).high_water_sequence

        broadcast(
          message.room_id,
          "receipt.read",
          receipt
          |> receipt_payload()
          |> Map.put(:room_id, message.room_id)
          |> Map.put(:through_sequence, cursor)
        )

        broadcast(message.room_id, "unread.updated", %{
          room_id: message.room_id,
          user_id: user_id,
          unread_count: unread_count,
          last_read_sequence: cursor,
          high_water_sequence: high_water_sequence
        })

        broadcast_inbox_update(user_id, message.room_id, "receipt.read")
        {:ok, receipt}
      end
    else
      reason -> {:error, reason}
    end
  end

  def presence_visible_user_ids(_viewer_id, []), do: []

  def presence_visible_user_ids(viewer_id, user_ids) do
    from(viewer in RoomMember,
      join: subject in RoomMember,
      on:
        viewer.room_id == subject.room_id and is_nil(viewer.left_sequence) and
          is_nil(subject.left_sequence),
      join: room in Room,
      on: room.id == viewer.room_id,
      where:
        viewer.user_id == ^viewer_id and subject.user_id in ^user_ids and room.frozen == false and
          is_nil(viewer.hidden_at) and is_nil(viewer.archived_at) and is_nil(subject.hidden_at) and
          is_nil(subject.archived_at),
      distinct: true,
      select: subject.user_id
    )
    |> Repo.all()
  end

  def presence_viewer_ids(subject_id) do
    from(viewer in RoomMember,
      join: subject in RoomMember,
      on:
        viewer.room_id == subject.room_id and is_nil(viewer.left_sequence) and
          is_nil(subject.left_sequence),
      join: room in Room,
      on: room.id == viewer.room_id,
      where:
        subject.user_id == ^subject_id and room.frozen == false and is_nil(viewer.hidden_at) and
          is_nil(viewer.archived_at) and is_nil(subject.hidden_at) and is_nil(subject.archived_at),
      distinct: true,
      select: viewer.user_id
    )
    |> Repo.all()
  end

  def max_members, do: @max_members

  ## Internal

  def message_multi(%Multi{} = multi, name, %Room{} = room, sender_id, attrs, opts \\ []) do
    params =
      attrs
      |> stringify_keys()
      |> Map.put("room_id", room.id)
      |> Map.put("sender_id", sender_id)
      |> Map.put_new("type", "text")
      |> Map.put_new("custom", %{})
      |> Map.put_new("silent", false)

    multi
    |> Multi.run({name, :ledger}, fn repo, _changes ->
      with {:ok, ledger} <-
             Ledger.prepare(
               repo,
               room.id,
               sender_id,
               params["client_message_id"],
               "message.create",
               params
             ),
           :ok <- authorize_send_locked(repo, ledger, sender_id, opts) do
        {:ok, ledger}
      end
    end)
    |> Multi.run(name, fn repo, changes ->
      ledger = Map.fetch!(changes, {name, :ledger})

      if ledger.replay do
        case repo.get(Message, ledger.replay.message_id) do
          %Message{} = message -> {:ok, message}
          nil -> {:error, :operation_corrupt}
        end
      else
        attrs =
          Map.merge(params, %{
            "sequence" => ledger.sequence,
            "revision" => 1,
            "last_event_sequence" => ledger.sequence,
            "request_fingerprint" => ledger.fingerprint
          })

        changeset =
          if Keyword.get(opts, :managed, false) do
            Message.managed_changeset(%Message{}, attrs)
          else
            Message.changeset(%Message{}, attrs)
          end

        repo.insert(changeset)
      end
    end)
    |> Multi.run({name, :event}, fn repo, changes ->
      ledger = Map.fetch!(changes, {name, :ledger})
      message = Map.fetch!(changes, name)

      if ledger.replay do
        {:ok, :replayed}
      else
        Ledger.insert_event(repo, %{
          room_id: room.id,
          sequence: ledger.sequence,
          type: "message.created",
          actor_id: sender_id,
          message_id: message.id,
          payload: message_event_payload(message)
        })
      end
    end)
    |> Multi.run({name, :operation}, fn repo, changes ->
      ledger = Map.fetch!(changes, {name, :ledger})
      message = Map.fetch!(changes, name)

      cond do
        ledger.replay ->
          {:ok, :replayed}

        is_nil(params["client_message_id"]) ->
          {:ok, :not_recorded}

        true ->
          Ledger.record_operation(repo, params["client_message_id"], %{
            room_id: room.id,
            actor_id: sender_id,
            operation_type: "message.create",
            request_fingerprint: ledger.fingerprint,
            event_sequence: ledger.sequence,
            message_id: message.id,
            result: %{
              "message_id" => message.id,
              "sequence" => message.sequence,
              "revision" => message.revision
            }
          })
      end
    end)
    |> Multi.run({name, :room_preview}, fn repo, changes ->
      if replayed?(changes, name) do
        {:ok, :replayed}
      else
        message = Map.fetch!(changes, name)
        locked_room = Map.fetch!(changes, {name, :ledger}).room

        locked_room
        |> Room.changeset(%{
          last_message_at: message.inserted_at,
          last_message_preview: message_preview(message),
          last_message_sender_id: preview_sender_id(message)
        })
        |> repo.update()
      end
    end)
    |> add_message_delivery_steps(name, room, sender_id, params, opts)
    |> Multi.run({name, :account_sync}, fn repo, changes ->
      if replayed?(changes, name),
        do: {:ok, :replayed},
        else: Sync.append_many(repo, active_member_ids(repo, room.id), room.id, "room.head")
    end)
    |> Multi.run({name, :dispatch_job}, fn repo, changes ->
      if replayed?(changes, name),
        do: {:ok, :replayed},
        else: Ledger.enqueue_dispatch(repo, room.id)
    end)
  end

  defp do_send(room, sender_id, attrs, opts) do
    name = :message

    case Multi.new() |> message_multi(name, room, sender_id, attrs, opts) |> Repo.transaction() do
      {:ok, changes} ->
        message = changes |> Map.fetch!(name) |> Repo.preload([:reactions, :receipts])

        if replayed?(changes, name) do
          {:ok, message, :replayed}
        else
          Ledger.dispatch(room.id)
          broadcast_inbox_for_room(room.id, "message.new")
          {:ok, message, :created}
        end

      {:error, _operation, reason, _changes} ->
        {:error, reason}
    end
  end

  defp add_message_delivery_steps(multi, name, room, sender_id, params, opts) do
    multi =
      if Map.get(params, "silent", false) do
        Multi.put(multi, {name, :recipient_ids}, [])
      else
        multi
        |> Multi.run({name, :unread}, fn repo, changes ->
          if replayed?(changes, name) do
            {:ok, :replayed}
          else
            {count, nil} =
              from(m in RoomMember,
                where:
                  m.room_id == ^room.id and m.user_id != ^sender_id and
                    is_nil(m.left_sequence),
                update: [inc: [unread_count: 1]]
              )
              |> repo.update_all([])

            {:ok, count}
          end
        end)
        |> Multi.run({name, :unhide}, fn repo, changes ->
          if replayed?(changes, name) do
            {:ok, :replayed}
          else
            result =
              from(m in RoomMember,
                where:
                  m.room_id == ^room.id and m.user_id != ^sender_id and
                    is_nil(m.left_sequence) and not is_nil(m.hidden_at)
              )
              |> repo.update_all(set: [hidden_at: nil, updated_at: DateTime.utc_now()])

            {:ok, result}
          end
        end)
        |> Multi.run({name, :recipient_ids}, fn repo, changes ->
          if replayed?(changes, name) do
            {:ok, []}
          else
            recipient_ids =
              if Keyword.get(opts, :notify, true) do
                from(m in RoomMember,
                  where:
                    m.room_id == ^room.id and m.user_id != ^sender_id and
                      is_nil(m.left_sequence),
                  select: m.user_id
                )
                |> repo.all()
              else
                []
              end

            {:ok, recipient_ids}
          end
        end)
      end

    Multi.run(multi, {name, :notification_jobs}, fn _repo, changes ->
      message = Map.fetch!(changes, name)
      recipient_ids = Map.fetch!(changes, {name, :recipient_ids})

      # With the Noop adapter no push is ever delivered, so no job is enqueued.
      recipient_ids = if Narada.Push.adapter() == Narada.Push.Noop, do: [], else: recipient_ids

      Enum.reduce_while(recipient_ids, {:ok, []}, fn recipient_id, {:ok, jobs} ->
        event_key = notification_event_key(message.id, recipient_id)

        case %{event_key: event_key, message_id: message.id, recipient_id: recipient_id}
             |> MessageNotificationWorker.new()
             |> Oban.insert() do
          {:ok, job} -> {:cont, {:ok, [job | jobs]}}
          {:error, changeset} -> {:halt, {:error, changeset}}
        end
      end)
    end)
  end

  @media_types ~w(image file audio)

  @doc """
  Who the inbox preview credits with a message. A system notice is posted under a
  member's id (the server needs a sender) but nobody wrote it, so it has no author:
  otherwise the inbox reads "You: Chat started."
  """
  def preview_sender_id(msg) do
    type = Map.get(msg, :type) || Map.get(msg, "type")

    if type == "system",
      do: nil,
      else: Map.get(msg, :sender_id) || Map.get(msg, "sender_id")
  end

  @doc """
  Inbox / push preview for a message. Never falls back to raw type names like "custom".
  Media types prefer type labels unless `body` is a real caption (not a filename).
  """
  def message_preview(msg) do
    type = Map.get(msg, :type) || Map.get(msg, "type")
    body = Map.get(msg, :body) || Map.get(msg, "body")
    custom = Map.get(msg, :custom) || Map.get(msg, "custom") || %{}
    trimmed = if is_binary(body), do: String.trim(body), else: ""

    cond do
      type in @media_types and (trimmed == "" or media_filename_body?(trimmed, custom)) ->
        type_preview(type, custom)

      trimmed != "" ->
        String.slice(trimmed, 0, 120)

      true ->
        type_preview(type, custom)
    end
  end

  # Upload filenames (voice_….m4a) must not leak into inbox/push previews.
  defp media_filename_body?(body, custom) when is_binary(body) do
    name = custom_str(custom, "name")

    cond do
      is_binary(name) and name != "" and body == name -> true
      body in ~w(image audio file) -> true
      Regex.match?(~r/^(voice_|photo_|camera_|IMG_)/i, body) -> true
      Regex.match?(~r/\.(m4a|mp3|mp4|mov|jpg|jpeg|png|heic|webp|gif)$/i, body) -> true
      true -> false
    end
  end

  defp type_preview("image", custom) do
    case custom_str(custom, "message_type") do
      "sticker" -> "Sticker"
      "gif" -> "GIF"
      _ -> "Photo"
    end
  end

  defp type_preview("file", custom) do
    case custom_str(custom, "name") do
      name when is_binary(name) and name != "" -> String.slice(name, 0, 120)
      _ -> "Document"
    end
  end

  defp type_preview("audio", _custom), do: "Voice message"

  defp type_preview("custom", custom) do
    kind =
      custom_str(custom, "message_type") || custom_str(custom, "reference_type") ||
        custom_str(custom, "type")

    case kind do
      "sticker" ->
        "Sticker"

      "gif" ->
        "GIF"

      "location" ->
        case custom_str(custom, "address") do
          addr when is_binary(addr) and addr != "" -> String.slice(addr, 0, 120)
          _ -> "Location"
        end

      _ ->
        "Message"
    end
  end

  defp type_preview(_type, _custom), do: "Message"

  defp custom_str(custom, key) when is_map(custom) do
    case Map.get(custom, key) do
      v when is_binary(v) ->
        v

      _ ->
        try do
          case Map.get(custom, String.to_existing_atom(key)) do
            v when is_binary(v) -> v
            _ -> nil
          end
        rescue
          ArgumentError -> nil
        end
    end
  end

  defp custom_str(_, _), do: nil

  defp recipient_allows_push?(recipient_id) do
    case Presence.fetch_intent(recipient_id) do
      {:ok, %{intent: intent}} -> intent != "dnd"
      _ -> false
    end
  end

  defp message_read?(%Message{sequence: sequence} = message, recipient_id)
       when is_integer(sequence) and sequence > 0 do
    Repo.exists?(
      from member in RoomMember,
        where:
          member.room_id == ^message.room_id and member.user_id == ^recipient_id and
            is_nil(member.left_sequence) and
            member.last_read_sequence >= ^message.sequence
    )
  end

  defp message_read?(%Message{} = message, recipient_id) do
    Repo.exists?(
      from receipt in Receipt,
        join: read_message in Message,
        on: read_message.id == receipt.message_id,
        where:
          read_message.room_id == ^message.room_id and
            read_message.inserted_at >= ^message.inserted_at and
            receipt.user_id == ^recipient_id and
            not is_nil(receipt.read_at)
    )
  end

  # Runs after Ledger.prepare has locked the room. Replays skip it, so a retry
  # after a freeze returns the original message.
  defp authorize_send_locked(_repo, %{replay: replay}, _sender_id, _opts) when replay != nil,
    do: :ok

  defp authorize_send_locked(repo, %{room: room}, sender_id, opts) do
    if Keyword.get(opts, :authorize, true),
      do: authorize_locked(repo, room, sender_id, :send),
      else: :ok
  end

  defp authorize_locked(repo, %Room{} = room, user_id, action) do
    member =
      repo.one(
        from m in RoomMember,
          where: m.room_id == ^room.id and m.user_id == ^user_id and is_nil(m.left_sequence)
      )

    Policy.authorize(room, member, action)
  end

  defp authorize_action(%Room{} = room, user_id, action, ctx \\ %{}) do
    Policy.authorize(room, get_member(room.id, user_id), action, ctx)
  end

  defp mutation_context(message_id, user_id, expected_room_id) do
    with {:ok, room_id} <- Ecto.UUID.cast(expected_room_id),
         %Room{} = room <- get_room(room_id) || :not_found,
         true <- member?(room.id, user_id) || :forbidden,
         {:ok, id} <- Ecto.UUID.cast(message_id),
         %Message{} = message <- Repo.get_by(Message, id: id, room_id: room.id) || :not_found do
      {:ok, message, room}
    else
      :error -> {:error, :not_found}
      reason when reason in [:not_found, :forbidden] -> {:error, reason}
      _ -> {:error, :not_found}
    end
  end

  # Policy decides first (membership, frozen, send flags, the edit window); the message
  # rules (author, deleted, managed) come after it.
  defp editable?(message, room, user_id) do
    with :ok <-
           authorize_action(room, user_id, :edit_own, %{age_seconds: message_age_seconds(message)}) do
      message_rules(message, user_id)
    end
  end

  defp deletable?(message, user_id), do: message_rules(message, user_id)

  defp message_rules(message, user_id) do
    cond do
      message.sender_id != user_id -> {:error, :forbidden}
      not is_nil(message.deleted_at) -> {:error, :already_deleted}
      managed_message?(message) -> {:error, :managed}
      true -> :ok
    end
  end

  defp hideable?(message) do
    if is_nil(message.deleted_at), do: :ok, else: {:error, :already_deleted}
  end

  defp mutable_state?(%Message{deleted_at: nil}), do: :ok
  defp mutable_state?(%Message{}), do: {:error, :already_deleted}

  defp managed_message?(message) do
    message.type == "system" or message.silent
  end

  defp message_age_seconds(message),
    do: DateTime.diff(DateTime.utc_now(), message.inserted_at, :second)

  defp upsert_receipt(message_id, user_id, field) do
    now = DateTime.utc_now()

    attrs = %{message_id: message_id, user_id: user_id} |> Map.put(field, now)

    %Receipt{}
    |> Receipt.changeset(attrs)
    |> Repo.insert(
      on_conflict:
        from(r in Receipt,
          update: [
            set: [
              {^field,
               fragment("COALESCE(?, ?)", field(r, ^field), type(^now, :utc_datetime_usec))}
            ]
          ]
        ),
      conflict_target: [:message_id, :user_id],
      returning: true
    )
    |> tap(fn
      {:ok, receipt} when field == :delivered_at ->
        msg = Repo.get(Message, message_id)
        if msg, do: broadcast(msg.room_id, "receipt.delivered", receipt_payload(receipt))

      _ ->
        :ok
    end)
  end

  defp insert_member!(room, attrs) do
    attrs =
      attrs
      |> stringify_keys()
      |> Map.put("room_id", room.id)
      |> Map.put_new("joined_sequence", room.high_water_sequence)
      |> Map.put_new("history_start_sequence", 1)

    %RoomMember{}
    |> RoomMember.changeset(attrs)
    |> Repo.insert()
  end

  defp add_membership_epoch(room, attrs, opts) do
    user_id = attrs[:user_id] || attrs["user_id"]

    result =
      Repo.transaction(fn ->
        locked_room = Repo.one!(from r in Room, where: r.id == ^room.id, lock: "FOR UPDATE")

        active_members =
          from(member in RoomMember,
            where: member.room_id == ^room.id and is_nil(member.left_sequence),
            lock: "FOR UPDATE"
          )
          |> Repo.all()

        cond do
          Keyword.get(opts, :require_group, false) and locked_room.kind != "group" ->
            Repo.rollback(:not_group)

          Enum.any?(active_members, &(&1.user_id == user_id)) ->
            Repo.rollback(:already_member)

          length(active_members) >= @max_members ->
            Repo.rollback(:too_many_members)

          true ->
            generation =
              case latest_membership(locked_room.id, user_id) do
                nil -> 1
                member -> member.generation + 1
              end

            {:ok, ledger} =
              Ledger.allocate(
                Repo,
                locked_room,
                Ledger.fingerprint(%{user_id: user_id, generation: generation})
              )

            member_attrs =
              attrs
              |> stringify_keys()
              |> Map.put("generation", generation)
              |> Map.put("joined_sequence", ledger.sequence)
              |> Map.put_new("history_start_sequence", ledger.sequence + 1)
              |> Map.put_new("last_read_sequence", ledger.sequence)

            member =
              case insert_member!(ledger.room, member_attrs) do
                {:ok, member} -> member
                {:error, changeset} -> Repo.rollback(changeset)
              end

            {:ok, _event} =
              Ledger.insert_event(Repo, %{
                room_id: room.id,
                sequence: ledger.sequence,
                type: "membership.joined",
                actor_id: Keyword.get(opts, :actor_id),
                payload: member_payload(member)
              })

            active_ids = Enum.map(active_members, & &1.user_id)
            {:ok, _} = Sync.append(Repo, member.user_id, room.id, "membership.joined")
            {:ok, _} = Sync.append_many(Repo, active_ids, room.id, "room.head")
            {:ok, _job} = Ledger.enqueue_dispatch(Repo, room.id)
            member
        end
      end)

    case result do
      {:ok, member} ->
        Ledger.dispatch(room.id)
        {:ok, member}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp latest_membership(room_id, user_id) do
    from(member in RoomMember,
      where: member.room_id == ^room_id and member.user_id == ^user_id,
      order_by: [desc: member.generation],
      limit: 1
    )
    |> Repo.one()
  end

  defp broadcast(room_id, event, payload) do
    PubSub.broadcast(Narada.PubSub, topic(room_id), {event, payload})
  end

  def message_json(%Message{} = m) do
    %{
      id: m.id,
      room_id: m.room_id,
      sender_id: m.sender_id,
      body: m.body,
      type: m.type,
      custom: m.custom,
      silent: m.silent,
      client_message_id: m.client_message_id,
      reply_to_id: m.reply_to_id,
      edited_at: m.edited_at,
      deleted_at: m.deleted_at,
      sequence: m.sequence,
      revision: m.revision,
      last_event_sequence: m.last_event_sequence,
      inserted_at: m.inserted_at,
      reactions: reactions_json(m.reactions || []),
      receipts: receipts_json(m.receipts || [])
    }
  end

  def publish_message(%Room{} = room, %Message{}) do
    Ledger.dispatch(room.id)
    broadcast_inbox_for_room(room.id, "message.new")

    :ok
  end

  defp finish_message_mutation({:ok, {message, replay?}}, room_id, inbox_reason) do
    message = Repo.preload(message, [:reactions, :receipts])

    unless replay? do
      Ledger.dispatch(room_id)
      broadcast_inbox_for_room(room_id, inbox_reason)
    end

    {:ok, message}
  end

  defp finish_message_mutation({:error, reason}, _room_id, _inbox_reason), do: {:error, reason}

  defp replay_message!(operation) do
    case Repo.get(Message, operation.message_id) do
      %Message{} = message -> message
      nil -> Repo.rollback(:operation_corrupt)
    end
  end

  # An edit or delete must not leave the earlier body readable in /events.
  defp redact_earlier_events!(%Message{} = message, sequence) do
    from(event in RoomEvent,
      where:
        event.room_id == ^message.room_id and event.message_id == ^message.id and
          event.type in ["message.created", "message.edited"] and event.sequence < ^sequence,
      update: [
        set: [
          payload:
            fragment(
              "? || jsonb_build_object('body', NULL, 'custom', '{}'::jsonb)",
              event.payload
            )
        ]
      ]
    )
    |> Repo.update_all([])

    :ok
  end

  defp insert_event!(ledger, type, actor_id, message, payload) do
    case Ledger.insert_event(Repo, %{
           room_id: message.room_id,
           sequence: ledger.sequence,
           type: type,
           actor_id: actor_id,
           message_id: message.id,
           payload: payload
         }) do
      {:ok, event} -> event
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp record_operation!(
         operation_id,
         operation_type,
         actor_id,
         message,
         ledger,
         event,
         result \\ nil
       ) do
    result =
      result ||
        %{
          "message_id" => message.id,
          "sequence" => message.sequence,
          "revision" => message.revision
        }

    case Ledger.record_operation(Repo, operation_id, %{
           room_id: message.room_id,
           actor_id: actor_id,
           operation_type: operation_type,
           request_fingerprint: ledger.fingerprint,
           event_sequence: event.sequence,
           message_id: message.id,
           result: result
         }) do
      {:ok, operation} -> operation
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp enqueue_dispatch!(room_id) do
    case Ledger.enqueue_dispatch(Repo, room_id) do
      {:ok, job} -> job
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp reaction_present?(message_id, user_id, emoji) do
    Repo.exists?(
      from reaction in Reaction,
        where:
          reaction.message_id == ^message_id and reaction.user_id == ^user_id and
            reaction.emoji == ^emoji
    )
  end

  defp apply_reaction_state!(message_id, user_id, emoji, true) do
    %Reaction{}
    |> Reaction.changeset(%{message_id: message_id, user_id: user_id, emoji: emoji})
    |> Repo.insert!()
  end

  defp apply_reaction_state!(message_id, user_id, emoji, false) do
    from(reaction in Reaction,
      where:
        reaction.message_id == ^message_id and reaction.user_id == ^user_id and
          reaction.emoji == ^emoji
    )
    |> Repo.delete_all()
  end

  defp reaction_result(%{"present" => true}), do: :added
  defp reaction_result(%{"present" => false}), do: :removed
  defp reaction_result(_result), do: :unchanged

  defp message_event_payload(%Message{} = message) do
    message
    |> Map.put(:reactions, [])
    |> Map.put(:receipts, [])
    |> message_json()
  end

  defp reactions_json(reactions) do
    Enum.map(reactions, fn r ->
      %{user_id: r.user_id, emoji: r.emoji}
    end)
  end

  defp receipts_json(receipts) do
    receipts
    |> Enum.flat_map(fn r ->
      cond do
        r.read_at ->
          [%{user_id: r.user_id, status: "read", at: r.read_at}]

        r.delivered_at ->
          [%{user_id: r.user_id, status: "delivered", at: r.delivered_at}]

        true ->
          []
      end
    end)
  end

  defp receipt_payload(%Receipt{} = r) do
    %{
      message_id: r.message_id,
      user_id: r.user_id,
      delivered_at: r.delivered_at,
      read_at: r.read_at
    }
  end

  defp member_payload(%RoomMember{} = member) do
    %{
      room_id: member.room_id,
      user_id: member.user_id,
      role: member.role,
      display_name: member.display_name,
      avatar_url: member.avatar_url,
      generation: member.generation,
      joined_sequence: member.joined_sequence,
      left_sequence: member.left_sequence,
      history_start_sequence: member.history_start_sequence,
      last_read_sequence: member.last_read_sequence,
      send_blocked: member.send_blocked
    }
  end

  defp maybe_preload(nil), do: nil
  defp maybe_preload(room), do: Repo.preload(room, :members)

  def inbox_json(%{room: %Room{} = room, membership: %RoomMember{} = membership} = row) do
    # Rows from list_inbox/list_archived/attach_visible_activity carry these already;
    # single-room callers (broadcasts) look them up here.
    latest_visible_message =
      Map.get_lazy(row, :visible_last_message, fn -> visible_last_message(room.id, membership) end)

    unread_count =
      Map.get_lazy(row, :visible_unread_count, fn -> visible_unread_count(room.id, membership) end)

    %{
      id: room.id,
      kind: room.kind,
      external_key: room.external_key,
      name: room.name,
      last_message_at: latest_visible_message && latest_visible_message.inserted_at,
      last_message_preview: latest_visible_message && message_preview(latest_visible_message),
      last_message_sender_id: latest_visible_message && preview_sender_id(latest_visible_message),
      unread_count: unread_count,
      high_water_sequence:
        (latest_visible_message && latest_visible_message.sequence) ||
          membership.history_start_sequence - 1,
      last_read_sequence: membership.last_read_sequence,
      membership_generation: membership.generation,
      history_start_sequence: membership.history_start_sequence,
      notifications_muted: membership.notifications_muted,
      archived: not is_nil(membership.archived_at),
      hidden: not is_nil(membership.hidden_at),
      members: Enum.map(room.members || [], &inbox_member_payload/1),
      policy: Policy.effective(room, membership)
    }
  end

  defp room_visible_messages(room_id, user_id, membership) do
    query =
      from(message in Message,
        left_join: hide in MessageHide,
        on: hide.message_id == message.id and hide.user_id == ^user_id,
        where:
          message.room_id == ^room_id and is_nil(message.deleted_at) and is_nil(hide.id) and
            message.sequence >= ^membership.history_start_sequence
      )

    if is_integer(membership.left_sequence) do
      from([message, _hide] in query, where: message.sequence <= ^membership.left_sequence)
    else
      query
    end
  end

  defp visible_unread_count(room_id, membership) do
    room_visible_messages(room_id, membership.user_id, membership)
    |> where(
      [message, _hide],
      message.sequence > ^membership.last_read_sequence and
        message.sender_id != ^membership.user_id and message.silent == false
    )
    |> Repo.aggregate(:count)
  end

  defp visible_last_message(room_id, membership) do
    room_visible_messages(room_id, membership.user_id, membership)
    |> order_by([message, _hide], desc: message.sequence)
    |> limit(1)
    |> select([message, _hide], message)
    |> Repo.one()
  end

  defp visible_to_member?(%Message{} = message, %RoomMember{} = membership) do
    sequence = message.sequence || 0

    sequence >= membership.history_start_sequence and
      (is_nil(membership.left_sequence) or sequence <= membership.left_sequence) and
      not Repo.exists?(
        from hide in MessageHide,
          where: hide.message_id == ^message.id and hide.user_id == ^membership.user_id
      )
  end

  defp escape_like(value) do
    value
    |> String.replace("!", "!!")
    |> String.replace("%", "!%")
    |> String.replace("_", "!_")
  end

  defp refresh_room_preview(room_id) do
    latest =
      from(message in Message,
        where: message.room_id == ^room_id and is_nil(message.deleted_at),
        order_by: [desc: message.sequence],
        limit: 1
      )
      |> Repo.one()

    case Repo.get(Room, room_id) do
      %Room{} = room ->
        attrs = %{
          last_message_at: latest && latest.inserted_at,
          last_message_preview: latest && message_preview(latest),
          last_message_sender_id: latest && preview_sender_id(latest)
        }

        room |> Room.changeset(attrs) |> Repo.update()

      nil ->
        {:error, :not_found}
    end
  end

  defp refresh_room_preview!(room_id) do
    case refresh_room_preview(room_id) do
      {:ok, room} -> room
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp refresh_unread_counts!(room_id) do
    from(member in RoomMember,
      where: member.room_id == ^room_id and is_nil(member.left_sequence),
      lock: "FOR UPDATE"
    )
    |> Repo.all()
    |> Enum.each(fn member ->
      member
      |> RoomMember.changeset(%{
        unread_count: visible_unread_count(room_id, member)
      })
      |> Repo.update!()
    end)
  end

  defp append_room_sync!(room_id, type) do
    case Sync.append_many(Repo, active_member_ids(Repo, room_id), room_id, type) do
      {:ok, events} -> events
      {:error, reason} -> Repo.rollback(reason)
    end
  end

  defp active_member_ids(repo, room_id) do
    from(member in RoomMember,
      where: member.room_id == ^room_id and is_nil(member.left_sequence),
      select: member.user_id
    )
    |> repo.all()
  end

  defp replayed?(changes, name), do: not is_nil(Map.fetch!(changes, {name, :ledger}).replay)

  defp broadcast_inbox_for_room(room_id, reason) do
    case get_room(room_id) do
      %Room{} = room ->
        Enum.each(room.members, fn membership ->
          broadcast_inbox(
            membership.user_id,
            inbox_json(%{room: room, membership: membership}),
            reason
          )
        end)

      nil ->
        :ok
    end
  end

  defp broadcast_inbox_update(user_id, room_id, reason) do
    with %Room{} = room <- get_room(room_id),
         %RoomMember{} = membership <- get_member(room.id, user_id) do
      broadcast_inbox(user_id, inbox_json(%{room: room, membership: membership}), reason)
    else
      _ -> :ok
    end
  end

  defp broadcast_inbox(user_id, payload, reason) do
    PubSub.broadcast(
      Narada.PubSub,
      inbox_topic(user_id),
      {"inbox.updated", Map.put(payload, :reason, reason)}
    )
  end

  defp inbox_member_payload(%RoomMember{} = member) do
    %{
      user_id: member.user_id,
      role: member.role,
      display_name: member.display_name,
      avatar_url: member.avatar_url,
      generation: member.generation,
      joined_sequence: member.joined_sequence,
      left_sequence: member.left_sequence,
      history_start_sequence: member.history_start_sequence,
      last_read_sequence: member.last_read_sequence
    }
  end

  defp validate_member_count(attrs, members) do
    kind = attrs[:kind] || attrs["kind"]
    user_ids = Enum.map(members, &(&1[:user_id] || &1["user_id"]))

    cond do
      length(members) > @max_members ->
        {:error, :too_many_members}

      kind == "direct" and (length(user_ids) != 2 or Enum.any?(user_ids, &is_nil/1)) ->
        {:error, :invalid_dm_members}

      kind == "direct" and length(Enum.uniq(user_ids)) != 2 ->
        {:error, :invalid_dm_members}

      true ->
        :ok
    end
  end

  defp stringify_keys(map) when is_map(map) do
    Map.new(map, fn
      {k, v} when is_atom(k) -> {Atom.to_string(k), v}
      {k, v} -> {k, v}
    end)
  end
end
