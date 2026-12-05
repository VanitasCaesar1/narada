defmodule Narada.Ledger.Verify do
  @moduledoc "Ordered-ledger invariant verification."

  import Ecto.Query

  alias Narada.Chat.{Message, Room, RoomEvent, RoomMember}
  alias Narada.Repo

  def verify do
    checks = [
      {:messages_missing_ledger, messages_missing_ledger()},
      {:duplicate_message_sequences, duplicate_message_sequences()},
      {:invalid_message_sequences, invalid_message_sequences()},
      {:invalid_member_sequences, invalid_member_sequences()},
      {:room_high_water_mismatch, room_high_water_mismatch()},
      {:event_stream_gap, event_stream_gap()}
    ]

    case Enum.reject(checks, fn {_name, count} -> count == 0 end) do
      [] -> :ok
      failures -> {:error, failures}
    end
  end

  defp messages_missing_ledger do
    Repo.aggregate(
      from(message in Message,
        where:
          is_nil(message.sequence) or is_nil(message.revision) or
            is_nil(message.last_event_sequence) or is_nil(message.request_fingerprint)
      ),
      :count
    )
  end

  defp duplicate_message_sequences do
    from(message in Message,
      where: not is_nil(message.sequence),
      group_by: [message.room_id, message.sequence],
      having: count(message.id) > 1,
      select: count(message.id)
    )
    |> Repo.all()
    |> length()
  end

  defp invalid_message_sequences do
    Repo.aggregate(
      from(message in Message,
        join: room in Room,
        on: room.id == message.room_id,
        where:
          message.sequence < 1 or message.revision < 1 or
            message.last_event_sequence < message.sequence or
            message.last_event_sequence > room.high_water_sequence
      ),
      :count
    )
  end

  defp invalid_member_sequences do
    Repo.aggregate(
      from(member in RoomMember,
        join: room in Room,
        on: room.id == member.room_id,
        where:
          member.joined_sequence < 0 or member.joined_sequence > room.high_water_sequence or
            member.history_start_sequence < 1 or
            member.history_start_sequence > room.high_water_sequence + 1 or
            member.last_read_sequence < 0 or member.last_read_sequence > room.high_water_sequence
      ),
      :count
    )
  end

  defp room_high_water_mismatch do
    Repo.one(
      from(room in Room,
        where:
          room.high_water_sequence !=
            fragment(
              "GREATEST(COALESCE((SELECT MAX(m.last_event_sequence) FROM messages m WHERE m.room_id = ?), 0), COALESCE((SELECT MAX(e.sequence) FROM room_events e WHERE e.room_id = ?), 0))",
              room.id,
              room.id
            ),
        select: count(room.id)
      )
    )
  end

  defp event_stream_gap do
    Repo.one(
      from(room in Room,
        left_join: event in RoomEvent,
        on: event.room_id == room.id,
        group_by: [room.id, room.high_water_sequence, room.event_floor_sequence],
        having:
          count(event.id) !=
            fragment(
              "GREATEST(? - ? + 1, 0)",
              room.high_water_sequence,
              room.event_floor_sequence
            ),
        select: room.id
      )
      |> subquery()
      |> then(fn query -> from(row in query, select: count()) end)
    )
  end
end
