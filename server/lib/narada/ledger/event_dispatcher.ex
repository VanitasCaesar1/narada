defmodule Narada.Ledger.EventDispatcher do
  @moduledoc false

  import Ecto.Query

  alias Phoenix.PubSub
  alias Narada.Chat.{Room, RoomEvent}
  alias Narada.Repo
  alias NaradaWeb.RoomEventJSON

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

          Enum.each(events, &publish/1)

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

  defp publish(event) do
    payload = RoomEventJSON.event(event)

    PubSub.broadcast(
      Narada.PubSub,
      Narada.Chat.topic(event.room_id),
      {"room.event", payload}
    )

    case legacy_event(event) do
      nil -> :ok
      legacy -> PubSub.broadcast(Narada.PubSub, Narada.Chat.topic(event.room_id), legacy)
    end
  end

  defp legacy_event(%RoomEvent{type: "message.created", payload: payload}),
    do: {"message.new", legacy_payload(payload)}

  defp legacy_event(%RoomEvent{type: "message.edited", payload: payload}),
    do: {"message.updated", legacy_payload(payload)}

  defp legacy_event(%RoomEvent{type: "message.deleted", payload: payload}),
    do: {"message.deleted", legacy_payload(payload)}

  defp legacy_event(%RoomEvent{type: type, payload: payload})
       when type in ["reaction.added", "reaction.removed"],
       do: {"reaction", legacy_payload(payload)}

  defp legacy_event(_event), do: nil

  @legacy_keys %{
    "actor_id" => :actor_id,
    "body" => :body,
    "client_message_id" => :client_message_id,
    "custom" => :custom,
    "deleted_at" => :deleted_at,
    "edited_at" => :edited_at,
    "emoji" => :emoji,
    "id" => :id,
    "inserted_at" => :inserted_at,
    "last_event_sequence" => :last_event_sequence,
    "message_id" => :message_id,
    "op" => :op,
    "reactions" => :reactions,
    "receipts" => :receipts,
    "reply_to_id" => :reply_to_id,
    "revision" => :revision,
    "room_id" => :room_id,
    "sender_id" => :sender_id,
    "sequence" => :sequence,
    "silent" => :silent,
    "type" => :type,
    "user_id" => :user_id
  }

  defp legacy_payload(payload) do
    Map.new(payload, fn {key, value} -> {Map.get(@legacy_keys, to_string(key), key), value} end)
  end
end
