defmodule Narada.Ledger do
  @moduledoc "Ordered room mutations, idempotent client operations, and ledger reads."

  import Ecto.Query

  alias Narada.Chat.{ClientOperation, Message, MessageHide, Room, RoomEvent, RoomMember}
  alias Narada.Ledger.EventDispatcherWorker
  alias Narada.Repo

  @default_limit 50
  @max_limit Narada.Limits.history_limit_max()

  def fingerprint(value) do
    value
    |> canonical_json()
    |> IO.iodata_to_binary()
    |> then(&:crypto.hash(:sha256, &1))
    |> Base.encode16(case: :lower)
  end

  def prepare(repo, room_id, actor_id, operation_id, operation_type, request) do
    with {:ok, state} <-
           inspect_operation(repo, room_id, actor_id, operation_id, operation_type, request) do
      if state.replay, do: {:ok, state}, else: allocate(repo, state.room, state.fingerprint)
    end
  end

  def inspect_operation(repo, room_id, actor_id, operation_id, operation_type, request) do
    fingerprint = fingerprint(request)
    room = repo.one(from room in Room, where: room.id == ^room_id, lock: "FOR UPDATE")

    with %Room{} <- room,
         {:ok, operation_id} <- cast_operation_id(operation_id) do
      case operation_id &&
             repo.get_by(ClientOperation,
               room_id: room.id,
               actor_id: actor_id,
               operation_id: operation_id
             ) do
        %ClientOperation{operation_type: ^operation_type, request_fingerprint: ^fingerprint} = op ->
          {:ok, %{room: room, fingerprint: fingerprint, sequence: op.event_sequence, replay: op}}

        %ClientOperation{} ->
          {:error, :operation_conflict}

        nil ->
          {:ok, %{room: room, fingerprint: fingerprint, sequence: nil, replay: nil}}
      end
    else
      nil -> {:error, :room_not_found}
      :error -> {:error, :invalid_operation_id}
    end
  end

  def allocate(repo, room, fingerprint) do
    sequence = room.high_water_sequence + 1

    room
    |> Room.changeset(%{high_water_sequence: sequence})
    |> repo.update()
    |> case do
      {:ok, locked_room} ->
        {:ok, %{room: locked_room, fingerprint: fingerprint, sequence: sequence, replay: nil}}

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  def record_operation(_repo, nil, _attrs), do: {:ok, :not_recorded}

  def record_operation(repo, operation_id, attrs) do
    %ClientOperation{}
    |> ClientOperation.changeset(Map.put(attrs, :operation_id, operation_id))
    |> repo.insert()
  end

  def insert_event(repo, attrs) do
    %RoomEvent{}
    |> RoomEvent.changeset(attrs)
    |> repo.insert()
  end

  def enqueue_dispatch(_repo, room_id) do
    %{room_id: room_id}
    |> EventDispatcherWorker.new()
    |> Oban.insert()
    |> case do
      {:ok, job} -> {:ok, job}
      {:error, changeset} -> {:error, changeset}
    end
  end

  def dispatch(room_id), do: Narada.Ledger.EventDispatcher.dispatch(room_id)

  @doc """
  The data of a room join reply: the room, the caller's membership and every active member
  (`read_watermarks`, ordered by user id). `NaradaWeb.RoomJSON.join_reply/1` renders it.
  """
  def join_metadata(room_id, user_id) do
    with %Room{} = room <- Repo.get(Room, room_id) || {:error, :room_not_found},
         %RoomMember{} = member <-
           active_membership(room_id, user_id) || {:error, :not_member} do
      read_watermarks =
        from(room_member in RoomMember,
          where: room_member.room_id == ^room_id and is_nil(room_member.left_sequence),
          order_by: [asc: room_member.user_id]
        )
        |> Repo.all()

      {:ok, %{room: room, member: member, read_watermarks: read_watermarks}}
    end
  end

  def history(room_id, user_id, opts \\ []) do
    with %Room{} = room <- Repo.get(Room, room_id) || {:error, :room_not_found},
         %RoomMember{} = member <-
           membership_epoch(room_id, user_id, Keyword.get(opts, :generation)) ||
             {:error, :not_member},
         {:ok, mode, cursor} <- history_cursor(opts),
         :ok <- check_history_floor(mode, cursor, member.history_start_sequence),
         high_water = epoch_high_water(room, member),
         :ok <- check_history_high_water(mode, cursor, high_water) do
      limit = bounded_limit(opts)

      base =
        visible_messages(room_id, user_id, member.history_start_sequence, member.left_sequence)

      {messages, has_more} = history_page(base, mode, cursor, limit)

      messages = Repo.preload(messages, [:reactions, :receipts, :attachments])
      {next_before, next_after} = history_cursors(mode, messages, has_more, cursor, high_water)

      {:ok,
       %{
         data: messages,
         has_more: has_more,
         next_before_sequence: next_before,
         next_after_sequence: next_after,
         history_start_sequence: member.history_start_sequence,
         history_end_sequence: member.left_sequence,
         membership_generation: member.generation
       }}
    end
  end

  def replay(room_id, user_id, after_sequence, opts \\ [])

  def replay(room_id, user_id, after_sequence, opts)
      when is_integer(after_sequence) and after_sequence >= 0 do
    with %Room{} = room <- Repo.get(Room, room_id) || {:error, :room_not_found},
         %RoomMember{} = member <-
           membership_epoch(room_id, user_id, Keyword.get(opts, :generation)) ||
             {:error, :not_member},
         :ok <- check_replay_bounds(room, member, after_sequence) do
      limit = bounded_limit(opts)
      high_water = epoch_high_water(room, member)

      query =
        from(event in RoomEvent,
          left_join: hide in MessageHide,
          on: hide.message_id == event.message_id and hide.user_id == ^user_id,
          where:
            event.room_id == ^room_id and event.sequence > ^after_sequence and is_nil(hide.id),
          order_by: [asc: event.sequence],
          limit: ^(limit + 1)
        )

      query =
        if member.left_sequence,
          do: where(query, [event, _hide], event.sequence <= ^member.left_sequence),
          else: query

      rows = Repo.all(query)

      events = Enum.take(rows, limit)
      has_more = length(rows) > limit

      {:ok,
       %{
         data: events,
         has_more: has_more,
         next_after_sequence: replay_cursor(events, has_more, after_sequence, high_water),
         high_water_sequence: high_water,
         event_floor_sequence: max(room.event_floor_sequence, member.joined_sequence),
         membership_generation: member.generation
       }}
    end
  end

  def replay(_room_id, _user_id, _after_sequence, _opts), do: {:error, :invalid_cursor}

  defp cast_operation_id(nil), do: {:ok, nil}
  defp cast_operation_id(operation_id), do: Ecto.UUID.cast(operation_id)

  def membership_epoch(room_id, user_id), do: membership_epoch(room_id, user_id, nil)

  def membership_epoch(room_id, user_id, nil) do
    from(member in RoomMember,
      where: member.room_id == ^room_id and member.user_id == ^user_id,
      order_by: [desc: member.generation],
      limit: 1
    )
    |> Repo.one()
  end

  def membership_epoch(room_id, user_id, generation)
      when is_integer(generation) and generation > 0 do
    Repo.get_by(RoomMember, room_id: room_id, user_id: user_id, generation: generation)
  end

  def membership_epoch(_room_id, _user_id, _generation), do: nil

  def active_membership(room_id, user_id) do
    Repo.one(
      from member in RoomMember,
        where:
          member.room_id == ^room_id and member.user_id == ^user_id and
            is_nil(member.left_sequence)
    )
  end

  def authorized_at?(room_id, user_id, sequence) when is_integer(sequence) do
    Repo.exists?(
      from member in RoomMember,
        where:
          member.room_id == ^room_id and member.user_id == ^user_id and
            member.history_start_sequence <= ^sequence and
            (is_nil(member.left_sequence) or member.left_sequence >= ^sequence)
    )
  end

  def authorized_at?(_room_id, _user_id, _sequence), do: false

  defp visible_messages(room_id, user_id, floor, ceiling) do
    query =
      from(message in Message,
        left_join: hide in MessageHide,
        on: hide.message_id == message.id and hide.user_id == ^user_id,
        where: message.room_id == ^room_id and message.sequence >= ^floor and is_nil(hide.id)
      )

    if ceiling,
      do: where(query, [message, _hide], message.sequence <= ^ceiling),
      else: query
  end

  defp history_cursor(opts) do
    cursors =
      [
        before: Keyword.get(opts, :before),
        after: Keyword.get(opts, :after),
        around: Keyword.get(opts, :around)
      ]
      |> Enum.reject(fn {_mode, value} -> is_nil(value) end)

    case cursors do
      [] -> {:ok, :before, nil}
      [{mode, value}] when is_integer(value) and value >= 0 -> {:ok, mode, value}
      _ -> {:error, :invalid_cursor}
    end
  end

  defp check_history_floor(_mode, nil, _floor), do: :ok
  defp check_history_floor(:after, cursor, floor) when cursor >= floor - 1, do: :ok
  defp check_history_floor(_mode, cursor, floor) when cursor >= floor, do: :ok
  defp check_history_floor(_mode, _cursor, floor), do: {:error, {:history_floor, floor}}

  defp check_history_high_water(_mode, nil, _high_water), do: :ok

  defp check_history_high_water(:before, cursor, high_water) when cursor <= high_water + 1,
    do: :ok

  defp check_history_high_water(_mode, cursor, high_water) when cursor <= high_water, do: :ok

  defp check_history_high_water(_mode, _cursor, high_water),
    do: {:error, {:after_high_water, high_water}}

  defp history_page(query, :after, cursor, limit) do
    cursor = cursor || 0

    rows =
      query
      |> where([message, _hide], message.sequence > ^cursor)
      |> order_by([message, _hide], asc: message.sequence)
      |> limit(^(limit + 1))
      |> Repo.all()

    {Enum.take(rows, limit), length(rows) > limit}
  end

  defp history_page(query, :before, cursor, limit) do
    query = if cursor, do: where(query, [message, _hide], message.sequence < ^cursor), else: query

    rows =
      query
      |> order_by([message, _hide], desc: message.sequence)
      |> limit(^(limit + 1))
      |> Repo.all()

    {rows |> Enum.take(limit) |> Enum.reverse(), length(rows) > limit}
  end

  defp history_page(query, :around, cursor, limit) do
    before_count = div(limit, 2)
    after_count = limit - before_count

    before =
      query
      |> where([message, _hide], message.sequence < ^cursor)
      |> order_by([message, _hide], desc: message.sequence)
      |> limit(^before_count)
      |> Repo.all()
      |> Enum.reverse()

    following =
      query
      |> where([message, _hide], message.sequence >= ^cursor)
      |> order_by([message, _hide], asc: message.sequence)
      |> limit(^after_count)
      |> Repo.all()

    {before ++ following, false}
  end

  # A history page sets only the cursor of its direction. `before` is a Page cursor: null
  # exactly when `has_more` is false. `after` is a Log cursor and is never null. `around`
  # sets neither; clients page outward from its first and last message.
  defp history_cursors(:before, [first | _], true, _cursor, _high_water),
    do: {first.sequence, nil}

  defp history_cursors(:before, _messages, _has_more, _cursor, _high_water), do: {nil, nil}

  defp history_cursors(:after, messages, has_more, cursor, high_water),
    do: {nil, log_cursor(Enum.map(messages, & &1.sequence), has_more, cursor, high_water)}

  defp history_cursors(:around, _messages, _has_more, _cursor, _high_water), do: {nil, nil}

  defp replay_cursor(events, has_more, after_sequence, high_water),
    do: log_cursor(Enum.map(events, & &1.sequence), has_more, after_sequence, high_water)

  # While `has_more` is true the resume position is the last returned sequence. Once the log
  # is exhausted it is the high water, so a page whose newest rows were all hidden from the
  # caller still reaches it.
  defp log_cursor(sequences, true, _request_cursor, _high_water), do: List.last(sequences)

  defp log_cursor(sequences, false, request_cursor, high_water),
    do: Enum.max([high_water, request_cursor | sequences])

  defp check_replay_bounds(room, member, after_sequence) do
    floor = max(room.event_floor_sequence, member.joined_sequence)
    high_water = epoch_high_water(room, member)

    cond do
      after_sequence < floor - 1 ->
        {:error, {:event_floor, floor}}

      after_sequence > high_water ->
        {:error, {:after_high_water, high_water}}

      true ->
        :ok
    end
  end

  defp epoch_high_water(room, %RoomMember{left_sequence: nil}), do: room.high_water_sequence
  defp epoch_high_water(_room, member), do: member.left_sequence

  defp bounded_limit(opts),
    do: opts |> Keyword.get(:limit, @default_limit) |> max(1) |> min(@max_limit)

  defp canonical_json(%DateTime{} = value), do: Jason.encode!(DateTime.to_iso8601(value))

  defp canonical_json(value) when is_map(value) do
    entries =
      value
      |> Enum.map(fn {key, item} -> {to_string(key), item} end)
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.map(fn {key, item} -> [Jason.encode!(key), ?:, canonical_json(item)] end)

    [?{, Enum.intersperse(entries, ?,), ?}]
  end

  defp canonical_json(value) when is_list(value) do
    [?[, value |> Enum.map(&canonical_json/1) |> Enum.intersperse(?,), ?]]
  end

  defp canonical_json(value) when is_atom(value) and value not in [true, false, nil],
    do: Jason.encode!(Atom.to_string(value))

  defp canonical_json(value), do: Jason.encode!(value)
end
