defmodule NaradaWeb.RoomChannel do
  use NaradaWeb, :channel
  alias Narada.Chat
  alias Narada.Ledger
  alias Narada.Timestamp
  alias NaradaWeb.{ErrorJSON, MessageJSON, MessageParams, Params, Realtime, RoomJSON}
  alias NaradaWeb.Presence

  @client_events Realtime.client_events()["room"]

  # The rate limit class of each client event. A limited `typing` or `receipt:delivered` is
  # dropped silently (clients resend both); any other limited event gets `rate_limited`.
  @event_classes %{
    "message:send" => :send,
    "reaction:set" => :reaction,
    "typing" => :typing,
    "message:edit" => :write,
    "message:delete" => :write,
    "message:hide" => :write,
    "receipt:read" => :receipt,
    "receipt:delivered" => :receipt
  }
  @silent_when_limited ["typing", "receipt:delivered"]

  @doc "Maps every client event this channel handles to its rate limit class."
  @spec event_classes() :: %{String.t() => atom()}
  def event_classes, do: @event_classes

  @impl true
  def join("room:" <> room_id, _payload, socket) do
    user_id = socket.assigns.user_id

    # The topic takes the room's UUID. Anything else (an external key like "dm-…") is an
    # unknown room, so the join is answered with an error instead of crashing in member?/2.
    with {:ok, room_id} <- cast_id(room_id, :room_not_found),
         true <- Chat.member?(room_id, user_id) || {:error, :not_member},
         # Subscribe before reading the join metadata: an event committed during the join is
         # then either pushed or at or below the reply's `high_water_sequence`.
         :ok <- Phoenix.PubSub.subscribe(Narada.PubSub, Chat.topic(room_id)),
         {:ok, metadata} <- join_metadata(room_id, user_id) do
      send(self(), :after_join)
      {:ok, RoomJSON.join_reply(metadata), assign(socket, :room_id, room_id)}
    else
      {:error, reason} -> {:error, ErrorJSON.from_reason(reason)}
    end
  end

  defp join_metadata(room_id, user_id) do
    case Ledger.join_metadata(room_id, user_id) do
      {:ok, _metadata} = ok ->
        ok

      {:error, _reason} = error ->
        Phoenix.PubSub.unsubscribe(Narada.PubSub, Chat.topic(room_id))
        error
    end
  end

  @impl true
  def handle_info(:after_join, socket) do
    {:ok, _} =
      Presence.track(socket, socket.assigns.user_id, %{
        online_at: Timestamp.encode(DateTime.utc_now()),
        typing: false
      })

    push(socket, "presence_state", Presence.list(socket))
    {:noreply, socket}
  end

  # The member's own `membership.left` is the last thing its channel pushes.
  def handle_info(
        {"room.event" = event,
         %{type: "membership.left", payload: %{"user_id" => user_id}} = payload},
        socket
      )
      when user_id == socket.assigns.user_id do
    push(socket, event, payload)
    {:stop, :normal, socket}
  end

  def handle_info({event, payload}, socket) when is_binary(event) do
    push(socket, event, payload)
    {:noreply, socket}
  end

  # Typing ends when the person sends or goes away; the server clears "typing…" on
  # terminate, so a dropped connection does not leave it stuck on the other side.
  @impl true
  def terminate(_reason, socket) do
    if Map.get(socket.assigns, :typing, false), do: set_typing(socket, false)
    :ok
  end

  defp set_typing(socket, typing) do
    Presence.update(socket, socket.assigns.user_id, fn meta -> Map.put(meta, :typing, typing) end)
    Realtime.typing(socket, socket.assigns.user_id, typing)
    assign(socket, :typing, typing)
  end

  @impl true
  def handle_in(event, payload, socket) do
    with true <- counts?(event, payload, socket),
         {:error, :rate_limited} <-
           NaradaWeb.RateLimitClasses.check_event(@event_classes, event, socket.assigns.user_id) do
      if event in @silent_when_limited,
        do: {:reply, {:ok, %{}}, socket},
        else: error_reply(:rate_limited, socket)
    else
      _ -> run(event, payload, socket)
    end
  end

  # A "typing" of false while not typing changes nothing, so it is not counted.
  defp counts?("typing", %{"typing" => false}, socket),
    do: Map.get(socket.assigns, :typing, false)

  defp counts?(_event, _payload, _socket), do: true

  defp run("message:send", payload, socket) when is_map(payload) do
    with {:ok, params} <- MessageParams.send(payload),
         {:ok, msg} <- Chat.send_message(socket.assigns.room_id, socket.assigns.user_id, params) do
      socket =
        if Map.get(socket.assigns, :typing, false), do: set_typing(socket, false), else: socket

      {:reply, {:ok, MessageJSON.message(msg)}, socket}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("typing", %{"typing" => typing}, socket) when is_boolean(typing) do
    cond do
      # Same state again: clients resend "true" every few seconds; nothing new to tell anyone.
      Map.get(socket.assigns, :typing, false) == typing and typing == false ->
        {:reply, {:ok, %{}}, socket}

      true ->
        {:reply, {:ok, %{}}, set_typing(socket, typing)}
    end
  end

  defp run("receipt:delivered", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload) do
      case Chat.mark_delivered(message_id, socket.assigns.user_id, socket.assigns.room_id) do
        {:ok, _receipt} ->
          _ =
            Narada.Devices.mark_room_delivered(
              socket.assigns.device_id,
              socket.assigns.user_id,
              socket.assigns.room_id,
              Chat.message_sequence(message_id)
            )

          {:reply, {:ok, %{}}, socket}

        {:error, reason} ->
          error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("receipt:read", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload) do
      case Chat.mark_read(message_id, socket.assigns.user_id, socket.assigns.room_id) do
        {:ok, receipt} ->
          state = Chat.read_state(receipt, socket.assigns.room_id, socket.assigns.user_id)
          {:reply, {:ok, RoomJSON.read_state(state)}, socket}

        {:error, reason} ->
          error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("message:edit", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload),
         {:ok, params} <- MessageParams.edit(payload, message_id),
         {:ok, msg} <- Chat.edit_message(socket.assigns.user_id, socket.assigns.room_id, params) do
      {:reply, {:ok, MessageJSON.message(msg)}, socket}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("message:delete", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload),
         {:ok, params} <- MessageParams.delete(payload, message_id),
         {:ok, msg} <-
           Chat.delete_message(socket.assigns.user_id, socket.assigns.room_id, params) do
      {:reply, {:ok, MessageJSON.message(msg)}, socket}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("message:hide", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload) do
      case Chat.hide_message(message_id, socket.assigns.user_id, socket.assigns.room_id) do
        {:ok, _} -> {:reply, {:ok, %{}}, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("reaction:set", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload),
         {:ok, params} <- MessageParams.reaction(payload, message_id),
         {:ok, state} <-
           Chat.set_reaction(socket.assigns.user_id, socket.assigns.room_id, params) do
      {:reply, {:ok, MessageJSON.reaction_state(state, params.present)}, socket}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run(event, _payload, socket) when event in @client_events,
    do: error_reply(:invalid_payload, socket)

  defp run(_event, _payload, socket), do: error_reply(:unknown_event, socket)

  defp error_reply(reason, socket),
    do: {:reply, {:error, ErrorJSON.from_reason(reason)}, socket}

  defp cast_id(value, reason),
    do: if(Params.uuid?(value), do: {:ok, value}, else: {:error, reason})

  # `message_id` names the target of the event: missing, malformed or unknown are all
  # `message_not_found`.
  defp message_id(payload), do: cast_id(payload["message_id"], :message_not_found)
end
