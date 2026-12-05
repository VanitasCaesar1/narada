defmodule Narada.Sync do
  @moduledoc "Gap-free account-scoped change stream used to reconcile inbox state."

  import Ecto.Query

  alias Narada.Chat.{Room, RoomMember}
  alias Narada.Repo
  alias Narada.Sync.{UserSyncEvent, UserSyncState}

  @default_limit 100
  @max_limit 200
  @cursor_salt "user sync v1"
  @cursor_max_age 30 * 24 * 60 * 60

  def append(repo, user_id, room_id, type, payload \\ %{}) do
    append_many(repo, [user_id], room_id, type, payload)
  end

  def append_many(repo, user_ids, room_id, type, payload \\ %{}) do
    user_ids = user_ids |> Enum.uniq() |> Enum.sort()

    cond do
      user_ids == [] ->
        {:ok, 0}

      repo.in_transaction?() ->
        append_many_locked(repo, user_ids, room_id, type, payload)

      true ->
        repo.transaction(fn ->
          case append_many_locked(repo, user_ids, room_id, type, payload) do
            {:ok, count} -> count
            {:error, reason} -> repo.rollback(reason)
          end
        end)
    end
  end

  def fetch(user_id, nil, _opts), do: full_snapshot(user_id)

  def fetch(user_id, cursor, opts) when is_binary(cursor) do
    with {:ok, sequence} <- decode_cursor(cursor, user_id),
         state <- state(user_id),
         :ok <- check_floor(sequence, state),
         true <- sequence <= state.high_water_sequence || :after_high_water do
      limit = opts |> Keyword.get(:limit, @default_limit) |> max(1) |> min(@max_limit)

      rows =
        from(event in UserSyncEvent,
          where: event.user_id == ^user_id and event.sequence > ^sequence,
          order_by: [asc: event.sequence],
          limit: ^(limit + 1)
        )
        |> Repo.all()

      events = Enum.take(rows, limit)
      next_sequence = if events == [], do: sequence, else: List.last(events).sequence
      {changed_ids, removed_ids} = changed_rooms(events)

      {:ok,
       %{
         full_resync: false,
         rooms: room_heads(user_id, changed_ids),
         removals: removed_ids,
         next_cursor: encode_cursor(user_id, next_sequence),
         has_more: length(rows) > limit,
         high_water_sequence: state.high_water_sequence,
         floor_sequence: state.floor_sequence
       }}
    else
      :after_high_water -> {:error, :invalid_cursor}
      {:error, _reason} = error -> error
    end
  end

  def fetch(_user_id, _cursor, _opts), do: {:error, :invalid_cursor}

  def full_snapshot(user_id) do
    state = state(user_id)

    room_ids =
      from(member in RoomMember,
        where: member.user_id == ^user_id and is_nil(member.left_sequence),
        select: member.room_id
      )
      |> Repo.all()

    {:ok,
     %{
       full_resync: true,
       rooms: room_heads(user_id, room_ids),
       removals: [],
       next_cursor: encode_cursor(user_id, state.high_water_sequence),
       has_more: false,
       high_water_sequence: state.high_water_sequence,
       floor_sequence: state.floor_sequence
     }}
  end

  def current_sequence(user_id), do: state(user_id).high_water_sequence

  def prune_expired do
    cutoff = DateTime.add(DateTime.utc_now(), -@cursor_max_age, :second)

    user_ids =
      from(event in UserSyncEvent,
        where: event.inserted_at < ^cutoff,
        distinct: event.user_id,
        limit: 100,
        select: event.user_id
      )
      |> Repo.all()

    Enum.reduce(user_ids, 0, fn user_id, count ->
      {:ok, removed} =
        Repo.transaction(fn ->
          state =
            Repo.one!(
              from state in UserSyncState,
                where: state.user_id == ^user_id,
                lock: "FOR UPDATE"
            )

          expired_through =
            Repo.one(
              from event in UserSyncEvent,
                where: event.user_id == ^user_id and event.inserted_at < ^cutoff,
                select: max(event.sequence)
            )

          if expired_through do
            {deleted, _} =
              from(event in UserSyncEvent,
                where: event.user_id == ^user_id and event.sequence <= ^expired_through
              )
              |> Repo.delete_all()

            state
            |> UserSyncState.changeset(%{floor_sequence: expired_through + 1})
            |> Repo.update!()

            deleted
          else
            0
          end
        end)

      count + removed
    end)
  end

  defp state(user_id) do
    Repo.get(UserSyncState, user_id) || %UserSyncState{user_id: user_id}
  end

  defp append_many_locked(repo, user_ids, room_id, type, payload) do
    now = DateTime.utc_now()

    states =
      Enum.map(user_ids, fn user_id ->
        %{
          user_id: user_id,
          high_water_sequence: 0,
          floor_sequence: 1,
          inserted_at: now,
          updated_at: now
        }
      end)

    repo.insert_all(UserSyncState, states,
      on_conflict: :nothing,
      conflict_target: [:user_id]
    )

    locked_states =
      from(state in UserSyncState,
        where: state.user_id in ^user_ids,
        order_by: [asc: state.user_id],
        lock: "FOR UPDATE"
      )
      |> repo.all()

    {updated, _} =
      from(state in UserSyncState, where: state.user_id in ^user_ids)
      |> repo.update_all(inc: [high_water_sequence: 1], set: [updated_at: now])

    if updated == length(user_ids) and length(locked_states) == length(user_ids) do
      events =
        Enum.map(locked_states, fn state ->
          %{
            id: Ecto.UUID.generate(),
            user_id: state.user_id,
            sequence: state.high_water_sequence + 1,
            room_id: room_id,
            type: type,
            payload: payload,
            inserted_at: now
          }
        end)

      {inserted, _} = repo.insert_all(UserSyncEvent, events)

      if inserted == length(events),
        do: {:ok, inserted},
        else: {:error, :sync_append_failed}
    else
      {:error, :sync_append_failed}
    end
  end

  defp check_floor(sequence, state) when sequence >= state.floor_sequence - 1, do: :ok
  defp check_floor(_sequence, state), do: {:error, {:cursor_expired, state.floor_sequence}}

  defp changed_rooms(events) do
    events
    |> Enum.reduce(%{}, fn event, rooms ->
      if event.room_id do
        Map.put(rooms, event.room_id, Map.get(event.payload, "removed", false))
      else
        rooms
      end
    end)
    |> Enum.reduce({[], []}, fn
      {room_id, true}, {changed, removed} -> {changed, [room_id | removed]}
      {room_id, false}, {changed, removed} -> {[room_id | changed], removed}
    end)
  end

  defp room_heads(_user_id, []), do: []

  defp room_heads(user_id, room_ids) do
    from(room in Room,
      join: member in RoomMember,
      on:
        member.room_id == room.id and member.user_id == ^user_id and
          is_nil(member.left_sequence),
      where: room.id in ^room_ids,
      preload: [:members],
      select: %{room: room, membership: member}
    )
    |> Repo.all()
    |> Narada.Chat.attach_visible_activity()
    |> Enum.map(&Narada.Chat.inbox_json/1)
  end

  defp encode_cursor(user_id, sequence) do
    Phoenix.Token.sign(NaradaWeb.Endpoint, @cursor_salt, {user_id, sequence})
  end

  defp decode_cursor(cursor, user_id) do
    case Phoenix.Token.verify(NaradaWeb.Endpoint, @cursor_salt, cursor, max_age: @cursor_max_age) do
      {:ok, {^user_id, sequence}} when is_integer(sequence) and sequence >= 0 -> {:ok, sequence}
      {:error, :expired} -> {:error, :cursor_expired}
      _ -> {:error, :invalid_cursor}
    end
  end
end
