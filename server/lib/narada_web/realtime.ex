defmodule NaradaWeb.Realtime do
  @moduledoc """
  The one module that sends to a client topic, with one function per server event. Each
  function renders its payload through the JSON module of its shape, so what is broadcast is
  what the client receives, and every room-topic payload carries `room_id`.

  The channels keep their internal `chat:room:<id>` and `chat:inbox:<id>` subscriptions and
  push what arrives. `typing` is a fastlane broadcast from the room channel itself.
  """

  alias Narada.Chat
  alias Narada.Chat.{Receipt, RoomEvent}
  alias NaradaWeb.{ReceiptJSON, RoomEventJSON, RoomJSON, TypingJSON}
  alias Phoenix.PubSub

  @server_events ~w(room.event typing receipt.read receipt.delivered inbox.updated)

  @client_events %{
    "room" =>
      ~w(message:send typing receipt:delivered receipt:read message:edit message:delete message:hide reaction:set),
    "inbox" => [],
    "presence" => ~w(query intent:set activity:set)
  }

  @doc "The events the server pushes."
  @spec server_events() :: [String.t()]
  def server_events, do: @server_events

  @doc "The events a client sends, by topic kind."
  @spec client_events() :: %{String.t() => [String.t()]}
  def client_events, do: @client_events

  @doc "Publishes a stored ledger event to the room's subscribers as `room.event`."
  @spec room_event(String.t(), %RoomEvent{}) :: :ok | {:error, term()}
  def room_event(room_id, %RoomEvent{room_id: room_id} = event),
    do: room_broadcast(room_id, "room.event", RoomEventJSON.event(event))

  @doc "Tells the room's other members that `user_id` started or stopped typing."
  @spec typing(Phoenix.Socket.t(), String.t(), boolean()) :: :ok
  def typing(%Phoenix.Socket{} = socket, user_id, typing) do
    Phoenix.Channel.broadcast_from!(
      socket,
      "typing",
      TypingJSON.event(socket.assigns.room_id, user_id, typing)
    )
  end

  @doc "Publishes a member's new read position to the room."
  @spec receipt_read(String.t(), %{user_id: String.t(), last_read_sequence: integer()}) ::
          :ok | {:error, term()}
  def receipt_read(room_id, %{user_id: user_id, last_read_sequence: sequence}) do
    watermark =
      ReceiptJSON.watermark(%{room_id: room_id, user_id: user_id, last_read_sequence: sequence})

    room_broadcast(room_id, "receipt.read", watermark)
  end

  @doc "Publishes a member's delivery of a message to the room."
  @spec receipt_delivered(String.t(), %Receipt{}) :: :ok | {:error, term()}
  def receipt_delivered(room_id, %Receipt{} = receipt),
    do: room_broadcast(room_id, "receipt.delivered", ReceiptJSON.receipt(receipt, room_id))

  @doc "Sends `user_id` the changed room, as one row of `Narada.Chat.attach_visible_activity/1`."
  @spec inbox_updated(String.t(), RoomJSON.row(), String.t()) :: :ok | {:error, term()}
  def inbox_updated(user_id, row, reason) do
    PubSub.broadcast(
      Narada.PubSub,
      Chat.inbox_topic(user_id),
      {"inbox.updated", row |> RoomJSON.room() |> Map.put(:reason, reason)}
    )
  end

  defp room_broadcast(room_id, event, payload),
    do: PubSub.broadcast(Narada.PubSub, Chat.topic(room_id), {event, payload})
end
