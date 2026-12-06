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
  @snapshot_salt "user sync snapshot v1"
  @snapshot_max_age 3600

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

  @doc """
  The sync high water of each user as `%{user_id => version}` (0 for a user with no entries),
  in one query. A room object carries its user's `version`; read it **before** the room data
  so the object is never older than its version.
  """
  @spec versions([String.t()]) :: %{String.t() => non_neg_integer()}
  def versions([]), do: %{}

  def versions(user_ids) do
    found =
      from(state in UserSyncState,
        where: state.user_id in ^user_ids,
        select: {state.user_id, state.high_water_sequence}
      )
      |> Repo.all()
      |> Map.new()

    Map.new(user_ids, &{&1, Map.get(found, &1, 0)})
  end

  @doc """
  One page of the caller's sync stream. Without a cursor it starts a paged snapshot of the
  visible rooms, ordered by room id; a snapshot cursor returns the next snapshot page and an
  incremental cursor returns the changes since it. `opts[:limit]` defaults to 100 and is
  capped at 200.
  """
  def fetch(user_id, nil, opts) do
    %{^user_id => high_water} = versions([user_id])
    snapshot_page(user_id, high_water, nil, opts)
  end

  def fetch(user_id, cursor, opts) when is_binary(cursor) do
    case decode_any_cursor(cursor, user_id) do
      {:snapshot, high_water, last_room_id} ->
        snapshot_page(user_id, high_water, last_room_id, opts)

      {:incremental, sequence} ->
        incremental_page(user_id, sequence, opts)

      {:error, _reason} = error ->
        error
    end
  end

  def fetch(_user_id, _cursor, _opts), do: {:error, :invalid_cursor}

  @doc """
  Classifies a cursor for `user_id`: `{:snapshot, high_water, last_room_id}`,
  `{:incremental, sequence}` or `{:error, :sync_cursor_expired}` for a cursor that is
  expired, tampered with, issued to another user or unknown.
  """
  def decode_any_cursor(cursor, user_id) do
    case Phoenix.Token.verify(NaradaWeb.Endpoint, @snapshot_salt, cursor,
           max_age: @snapshot_max_age
         ) do
      {:ok, {^user_id, high_water, last_room_id}}
      when is_integer(high_water) and high_water >= 0 and is_binary(last_room_id) ->
        {:snapshot, high_water, last_room_id}

      _ ->
        case decode_cursor(cursor, user_id) do
          {:ok, sequence} -> {:incremental, sequence}
          error -> error
        end
    end
  end

  defp incremental_page(user_id, sequence, opts) do
    with %{^user_id => version} <- versions([user_id]),
         state <- state(user_id),
         :ok <- check_floor(sequence, state),
         true <- sequence <= state.high_water_sequence || {:error, :sync_cursor_expired} do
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
      {changed_ids, removals, message_hides} = changed_rooms(events)
      {rooms, hidden} = room_heads(user_id, version, changed_ids)
      sequences = newest_sequences(events)

      {:ok,
       %{
         full_resync: false,
         rooms: rooms,
         removals: removals ++ hidden_removals(hidden, sequences),
         message_hides: message_hides,
         next_cursor: encode_cursor(user_id, next_sequence),
         has_more: length(rows) > limit
       }}
    end
  end

  # `has_more` is true until the last page; its `next_cursor` is an incremental cursor at the
  # high water read when the snapshot began. Room versions are read live on each page.
  defp snapshot_page(user_id, high_water, last_room_id, opts) do
    state = state(user_id)

    with :ok <- check_floor(high_water, state),
         true <- high_water <= state.high_water_sequence || {:error, :sync_cursor_expired} do
      limit = opts |> Keyword.get(:limit, @default_limit) |> max(1) |> min(@max_limit)

      query =
        from(member in RoomMember,
          where:
            member.user_id == ^user_id and is_nil(member.left_sequence) and
              is_nil(member.hidden_at),
          order_by: [asc: member.room_id],
          limit: ^(limit + 1),
          select: member.room_id
        )

      query = if last_room_id, do: where(query, [m], m.room_id > ^last_room_id), else: query
      rows = Repo.all(query)
      room_ids = Enum.take(rows, limit)
      has_more = length(rows) > limit

      %{^user_id => version} = versions([user_id])
      {rooms, _hidden} = room_heads(user_id, version, room_ids)

      next_cursor =
        if has_more,
          do: encode_snapshot_cursor(user_id, high_water, List.last(room_ids)),
          else: encode_cursor(user_id, high_water)

      {:ok,
       %{
         full_resync: true,
         rooms: Enum.sort_by(rooms, & &1.room.id),
         removals: [],
         message_hides: [],
         next_cursor: next_cursor,
         has_more: has_more
       }}
    end
  end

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
  defp check_floor(_sequence, _state), do: {:error, :sync_cursor_expired}

  # The newest entry of each room decides. A `membership.left` or `room.hidden` entry is a
  # removal and its type names the reason; any other entry marks the room as changed.
  # Returns `{changed_room_ids, removals, message_hides}` with `removals` as
  # `[%{id:, reason:, version:}]`; `version` is the sequence of the entry that decided.
  # `message_hides` is `[%{room_id:, message_id:}]` for each `message.hidden` entry, in sync
  # order; the room still counts as changed.
  @doc false
  def changed_rooms(events) do
    {changed, removals} =
      events
      |> Enum.reduce(%{}, fn event, rooms ->
        if event.room_id,
          do: Map.put(rooms, event.room_id, {removal_reason(event.type), event.sequence}),
          else: rooms
      end)
      |> Enum.sort()
      |> Enum.reduce({[], []}, fn
        {room_id, {nil, _sequence}}, {changed, removals} ->
          {[room_id | changed], removals}

        {room_id, {reason, sequence}}, {changed, removals} ->
          {changed, [%{id: room_id, reason: reason, version: sequence} | removals]}
      end)

    {Enum.reverse(changed), Enum.reverse(removals), message_hides(events)}
  end

  defp message_hides(events) do
    for %{type: "message.hidden", room_id: room_id, payload: %{"message_id" => message_id}} <-
          events,
        room_id != nil,
        do: %{room_id: room_id, message_id: message_id}
  end

  defp removal_reason("membership.left"), do: "left"
  defp removal_reason("room.hidden"), do: "hidden"
  defp removal_reason(_type), do: nil

  # `{rooms, hidden_room_ids}`: a changed room whose membership is hidden is not a room in
  # `/sync`; the caller reports it as a removal.
  defp room_heads(_user_id, _version, []), do: {[], []}

  defp room_heads(user_id, version, room_ids) do
    {hidden, visible} =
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
      |> Enum.split_with(&(not is_nil(&1.membership.hidden_at)))

    rooms =
      visible
      |> Narada.Chat.attach_visible_activity()
      |> Enum.map(&Map.put(&1, :version, version))

    {rooms, hidden |> Enum.map(& &1.room.id) |> Enum.sort()}
  end

  defp newest_sequences(events) do
    for event <- events, event.room_id, into: %{}, do: {event.room_id, event.sequence}
  end

  defp hidden_removals(room_ids, sequences),
    do: Enum.map(room_ids, &%{id: &1, reason: "hidden", version: Map.fetch!(sequences, &1)})

  defp encode_cursor(user_id, sequence) do
    Phoenix.Token.sign(NaradaWeb.Endpoint, @cursor_salt, {user_id, sequence})
  end

  defp encode_snapshot_cursor(user_id, high_water, last_room_id) do
    Phoenix.Token.sign(NaradaWeb.Endpoint, @snapshot_salt, {user_id, high_water, last_room_id})
  end

  defp decode_cursor(cursor, user_id) do
    case Phoenix.Token.verify(NaradaWeb.Endpoint, @cursor_salt, cursor, max_age: @cursor_max_age) do
      {:ok, {^user_id, sequence}} when is_integer(sequence) and sequence >= 0 -> {:ok, sequence}
      # Expired, tampered with, issued to another user: the client starts over either way.
      _ -> {:error, :sync_cursor_expired}
    end
  end
end
