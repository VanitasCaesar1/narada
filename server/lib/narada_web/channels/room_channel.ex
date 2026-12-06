defmodule NaradaWeb.RoomChannel do
  use NaradaWeb, :channel
  alias Narada.Chat
  alias Narada.Ledger
  alias NaradaWeb.{ErrorJSON, MessageJSON, RoomJSON}
  alias NaradaWeb.Presence

  @client_events ~w(message:send typing receipt:delivered receipt:read message:edit message:delete message:hide reaction:toggle reaction:set)

  @impl true
  def join("room:" <> room_id, _payload, socket) do
    user_id = socket.assigns.user_id

    # The topic takes the room's UUID. Anything else (an external key like "dm-…") is an
    # unknown room, so the join is answered with an error instead of crashing in member?/2.
    with {:ok, room_id} <- cast_id(room_id, :room_not_found),
         true <- Chat.member?(room_id, user_id) || {:error, :not_member},
         {:ok, metadata} <- Ledger.join_metadata(room_id, user_id) do
      :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.topic(room_id))
      send(self(), :after_join)
      {:ok, RoomJSON.join_reply(metadata), assign(socket, :room_id, room_id)}
    else
      {:error, reason} -> {:error, ErrorJSON.from_reason(reason)}
    end
  end

  @impl true
  def handle_info(:after_join, socket) do
    {:ok, _} =
      Presence.track(socket, socket.assigns.user_id, %{
        online_at: System.system_time(:second),
        typing: false
      })

    push(socket, "presence_state", Presence.list(socket))
    {:noreply, socket}
  end

  def handle_info({"member.removed" = event, %{user_id: user_id} = payload}, socket)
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
    broadcast_from!(socket, "typing", %{user_id: socket.assigns.user_id, typing: typing})
    assign(socket, :typing, typing)
  end

  @impl true
  def handle_in("message:send", payload, socket) when is_map(payload) do
    attrs = %{
      body: payload["body"],
      type: payload["type"] || "text",
      custom: payload["custom"] || %{},
      silent: payload["silent"] || false,
      reply_to_id: payload["reply_to_id"],
      client_message_id: payload["client_message_id"]
    }

    with :ok <- Narada.RateLimit.check(socket.assigns.user_id, :send),
         {:ok, msg} <- Chat.send_message(socket.assigns.room_id, socket.assigns.user_id, attrs) do
      socket =
        if Map.get(socket.assigns, :typing, false), do: set_typing(socket, false), else: socket

      {:reply, {:ok, MessageJSON.message(msg)}, socket}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("typing", %{"typing" => typing}, socket) when is_boolean(typing) do
    cond do
      # Same state again: clients resend "true" every few seconds; nothing new to tell anyone.
      Map.get(socket.assigns, :typing, false) == typing and typing == false ->
        {:reply, {:ok, %{}}, socket}

      Narada.RateLimit.check(socket.assigns.user_id, :typing) != :ok ->
        {:reply, {:ok, %{}}, socket}

      true ->
        {:reply, {:ok, %{}}, set_typing(socket, typing)}
    end
  end

  def handle_in("receipt:delivered", payload, socket) when is_map(payload) do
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

  def handle_in("receipt:read", payload, socket) when is_map(payload) do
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

  def handle_in("message:edit", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload),
         body when is_binary(body) <- payload["body"] do
      result =
        case optional_revision_and_operation(payload) do
          {:ok, nil, nil} ->
            Chat.edit_message(message_id, socket.assigns.user_id, socket.assigns.room_id, body)

          {:ok, expected_revision, operation_id} ->
            Chat.edit_message(
              message_id,
              socket.assigns.user_id,
              socket.assigns.room_id,
              body,
              expected_revision,
              operation_id
            )

          {:error, reason} ->
            {:error, reason}
        end

      case result do
        {:ok, msg} -> {:reply, {:ok, MessageJSON.message(msg)}, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
      _ -> error_reply(:invalid_payload, socket)
    end
  end

  def handle_in("message:delete", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload) do
      result =
        case optional_revision_and_operation(payload) do
          {:ok, nil, nil} ->
            Chat.delete_message(message_id, socket.assigns.user_id, socket.assigns.room_id)

          {:ok, expected_revision, operation_id} ->
            Chat.delete_message(
              message_id,
              socket.assigns.user_id,
              socket.assigns.room_id,
              expected_revision,
              operation_id
            )

          {:error, reason} ->
            {:error, reason}
        end

      case result do
        {:ok, msg} -> {:reply, {:ok, MessageJSON.message(msg)}, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("message:hide", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- message_id(payload) do
      case Chat.hide_message(message_id, socket.assigns.user_id, socket.assigns.room_id) do
        {:ok, _} -> {:reply, {:ok, %{}}, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("reaction:toggle", payload, socket) when is_map(payload) do
    with :ok <- Narada.RateLimit.check(socket.assigns.user_id, :reaction),
         {:ok, message_id} <- message_id(payload),
         {:ok, emoji} <- required_string(payload, "emoji") do
      case Chat.toggle_reaction(
             message_id,
             socket.assigns.user_id,
             emoji,
             socket.assigns.room_id
           ) do
        {:ok, _} -> {:reply, :ok, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("reaction:set", payload, socket) when is_map(payload) do
    with :ok <- Narada.RateLimit.check(socket.assigns.user_id, :reaction),
         {:ok, message_id} <- message_id(payload),
         {:ok, emoji} <- required_string(payload, "emoji"),
         present when is_boolean(present) <- payload["present"],
         {:ok, operation_id} <- cast_id(payload["operation_id"], :invalid_operation_id) do
      case Chat.set_reaction(
             message_id,
             socket.assigns.user_id,
             emoji,
             present,
             socket.assigns.room_id,
             operation_id
           ) do
        {:ok, state} ->
          {:reply, {:ok, MessageJSON.reaction_state(state, present)}, socket}

        {:error, reason} ->
          error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
      _ -> error_reply(:invalid_payload, socket)
    end
  end

  def handle_in(event, _payload, socket) when event in @client_events,
    do: error_reply(:invalid_payload, socket)

  def handle_in(_event, _payload, socket), do: error_reply(:unknown_event, socket)

  defp error_reply(reason, socket),
    do: {:reply, {:error, ErrorJSON.from_reason(reason)}, socket}

  defp cast_id(value, reason) do
    case Ecto.UUID.cast(value) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, reason}
    end
  end

  defp required_string(payload, key) do
    case payload[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, :invalid_payload}
    end
  end

  # `message_id` names the target of the event: missing, malformed or unknown are all
  # `message_not_found`.
  defp message_id(payload), do: cast_id(payload["message_id"], :message_not_found)

  defp optional_revision_and_operation(%{
         "expected_revision" => revision,
         "operation_id" => operation_id
       })
       when is_integer(revision) and revision >= 1 do
    case Ecto.UUID.cast(operation_id) do
      {:ok, operation_id} -> {:ok, revision, operation_id}
      :error -> {:error, :invalid_operation_id}
    end
  end

  defp optional_revision_and_operation(payload) do
    cond do
      is_nil(payload["expected_revision"]) and is_nil(payload["operation_id"]) ->
        {:ok, nil, nil}

      is_nil(payload["operation_id"]) ->
        {:error, :invalid_operation_id}

      true ->
        {:error, :invalid_expected_revision}
    end
  end
end
