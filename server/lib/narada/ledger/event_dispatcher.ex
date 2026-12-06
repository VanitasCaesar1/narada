defmodule Narada.Ledger.EventDispatcher do
  @moduledoc false

  import Ecto.Query

  alias Narada.Chat.{Room, RoomEvent}
  alias Narada.Repo
  alias NaradaWeb.{Realtime, RoomEventJSON}

  def dispatch(room_id) do
    Repo.transaction(fn ->
      case Repo.one(from room in Room, where: room.id == ^room_id, lock: "FOR UPDATE") do
        nil ->
          Repo.rollback(:object_missing)

        _room ->
          events =
            from(event in RoomEvent,
              where: event.room_id == ^room_id and is_nil(event.dispatched_at),
              order_by: [asc: event.sequence]
            )
            |> Repo.all()

          attachments = RoomEventJSON.attachments_for(events)
          Enum.each(events, &publish(&1, attachments))

          if events != [] do
            ids = Enum.map(events, & &1.id)
            now = DateTime.utc_now()

            from(event in RoomEvent, where: event.id in ^ids)
            |> Repo.update_all(set: [dispatched_at: now, updated_at: now])
          end

          length(events)
      end
    end)
  end

  defp publish(event, attachments) do
    Realtime.room_event(event.room_id, event, attachments)

    :telemetry.execute(
      [:narada, :ledger, :dispatch],
      %{
        insert_to_broadcast_us: DateTime.diff(DateTime.utc_now(), event.inserted_at, :microsecond)
      },
      %{type: event.type}
    )
  end
end
