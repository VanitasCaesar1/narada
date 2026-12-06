defmodule NaradaWeb.RoomEventJSON do
  @moduledoc """
  The `room.event` envelope, for `/events` pages and live `room.event` pushes. `payload` is
  the stored ledger payload rendered by `Narada.Ledger.EventType.render/2`.
  """

  alias Narada.Chat.RoomEvent
  alias Narada.Ledger.EventType
  alias Narada.Timestamp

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

  @spec event(%RoomEvent{}) :: t()
  def event(%RoomEvent{} = event) do
    %{
      id: event.id,
      room_id: event.room_id,
      sequence: event.sequence,
      type: event.type,
      actor_id: event.actor_id,
      message_id: event.message_id,
      payload: EventType.render(event.type, event.payload),
      created_at: Timestamp.encode(event.inserted_at)
    }
  end

  # `render/3` entry point for a replay page.
  def index(%{page: page}), do: %{page | data: Enum.map(page.data, &event/1)}
end
