defmodule NaradaWeb.RoomEventJSON do
  @moduledoc """
  The `room.event` envelope, for `/events` pages and live `room.event` pushes. `payload` is
  the stored ledger payload rendered by `Narada.Ledger.EventType.render/3`.
  """

  alias Narada.Attachments
  alias Narada.Chat.RoomEvent
  alias Narada.Ledger.EventType
  alias Narada.{Repo, Timestamp}

  @type t :: %{
          id: String.t(),
          room_id: String.t(),
          sequence: integer(),
          type: String.t(),
          actor_id: String.t() | nil,
          message_id: String.t() | nil,
          payload: map(),
          created_at: String.t()
        }

  @doc """
  The envelope of `event`. `attachments_by_message_id` is the map of
  `Narada.Attachments.active_by_message_ids/2`, loaded once for a page or batch of events.
  """
  @spec event(%RoomEvent{}, map()) :: t()
  def event(%RoomEvent{} = event, attachments_by_message_id \\ %{}) do
    %{
      id: event.id,
      room_id: event.room_id,
      sequence: event.sequence,
      type: event.type,
      actor_id: event.actor_id,
      message_id: event.message_id,
      payload: EventType.render(event.type, event.payload, attachments_by_message_id),
      created_at: Timestamp.encode(event.inserted_at)
    }
  end

  @doc "The message ids of `events` whose payload carries `attachments`, loaded in one query."
  @spec attachments_for([%RoomEvent{}]) :: map()
  def attachments_for(events) do
    ids =
      for %RoomEvent{type: type, message_id: id} <- events,
          type in ["message.created", "message.edited"],
          is_binary(id),
          uniq: true,
          do: id

    Attachments.active_by_message_ids(Repo, ids)
  end

  # `render/3` entry point for a replay page.
  def index(%{page: page}) do
    attachments = attachments_for(page.data)
    %{page | data: Enum.map(page.data, &event(&1, attachments))}
  end
end
