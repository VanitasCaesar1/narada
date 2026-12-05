defmodule NaradaWeb.RoomChannel do
  use NaradaWeb, :channel
  alias Narada.Chat
  alias Narada.Ledger
  alias NaradaWeb.Presence

  @impl true
  def join("room:" <> room_id, _payload, socket) do
    user_id = socket.assigns.user_id

    # The topic takes the room's UUID. Anything else (an external key like "dm-…") is not a
    # valid id, so the join is answered with an error instead of crashing in member?/2.
    with {:ok, room_id} <- Ecto.UUID.cast(room_id),
         true <- Chat.member?(room_id, user_id),
         {:ok, metadata} <- Ledger.join_metadata(room_id, user_id) do
      :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Chat.topic(room_id))
      send(self(), :after_join)
      {:ok, metadata, assign(socket, :room_id, room_id)}
    else
      :error -> {:error, %{reason: "room_id_required"}}
      _ -> {:error, %{reason: "unauthorized"}}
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

      {:reply, {:ok, Chat.message_json(msg)}, socket}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("typing", %{"typing" => typing}, socket) when is_boolean(typing) do
    cond do
      # Same state again: clients resend "true" every few seconds; nothing new to tell anyone.
      Map.get(socket.assigns, :typing, false) == typing and typing == false ->
        {:reply, :ok, socket}

      Narada.RateLimit.check(socket.assigns.user_id, :typing) != :ok ->
        {:reply, :ok, socket}

      true ->
        {:reply, :ok, set_typing(socket, typing)}
    end
  end

  def handle_in("receipt:delivered", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- required_uuid(payload, "message_id") do
      case Chat.mark_delivered(message_id, socket.assigns.user_id, socket.assigns.room_id) do
        {:ok, _receipt} ->
          _ =
            Narada.Devices.mark_room_delivered(
              socket.assigns.device_id,
              socket.assigns.user_id,
              socket.assigns.room_id,
              Chat.message_sequence(message_id)
            )

          {:reply, :ok, socket}

        {:error, reason} ->
          error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("receipt:read", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- required_uuid(payload, "message_id") do
      case Chat.mark_read(message_id, socket.assigns.user_id, socket.assigns.room_id) do
        {:ok, _} -> {:reply, :ok, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("message:edit", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- required_uuid(payload, "message_id"),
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
        {:ok, msg} -> {:reply, {:ok, Chat.message_json(msg)}, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
      _ -> error_reply(:invalid_payload, socket)
    end
  end

  def handle_in("message:delete", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- required_uuid(payload, "message_id") do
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
        {:ok, _} -> {:reply, :ok, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("message:hide", payload, socket) when is_map(payload) do
    with {:ok, message_id} <- required_uuid(payload, "message_id") do
      case Chat.hide_message(message_id, socket.assigns.user_id, socket.assigns.room_id) do
        {:ok, _} -> {:reply, :ok, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("reaction:toggle", payload, socket) when is_map(payload) do
    with :ok <- Narada.RateLimit.check(socket.assigns.user_id, :reaction),
         {:ok, message_id} <- required_uuid(payload, "message_id"),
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
         {:ok, message_id} <- required_uuid(payload, "message_id"),
         {:ok, emoji} <- required_string(payload, "emoji"),
         present when is_boolean(present) <- payload["present"],
         {:ok, operation_id} <- required_uuid(payload, "operation_id") do
      case Chat.set_reaction(
             message_id,
             socket.assigns.user_id,
             emoji,
             present,
             socket.assigns.room_id,
             operation_id
           ) do
        {:ok, state} -> {:reply, {:ok, %{state: state, present: present}}, socket}
        {:error, reason} -> error_reply(reason, socket)
      end
    else
      {:error, reason} -> error_reply(reason, socket)
      _ -> error_reply(:invalid_payload, socket)
    end
  end

  def handle_in(_event, _payload, socket), do: error_reply(:invalid_payload, socket)

  defp error_reply(reason, socket),
    do: {:reply, {:error, %{reason: error_reason(reason)}}, socket}

  defp error_reason(%Ecto.Changeset{}), do: "invalid"
  defp error_reason(reason) when is_atom(reason), do: Atom.to_string(reason)
  defp error_reason(reason) when is_binary(reason), do: reason
  defp error_reason(_reason), do: "invalid"

  defp required_string(payload, key) do
    case payload[key] do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, :invalid_payload}
    end
  end

  defp required_uuid(payload, key) do
    with {:ok, value} <- required_string(payload, key),
         {:ok, uuid} <- Ecto.UUID.cast(value) do
      {:ok, uuid}
    else
      _ -> {:error, :invalid_payload}
    end
  end

  defp optional_revision_and_operation(%{
         "expected_revision" => revision,
         "operation_id" => operation_id
       })
       when is_integer(revision) and revision >= 1 do
    case Ecto.UUID.cast(operation_id) do
      {:ok, operation_id} -> {:ok, revision, operation_id}
      :error -> {:error, :invalid_payload}
    end
  end

  defp optional_revision_and_operation(payload) do
    if is_nil(payload["expected_revision"]) and is_nil(payload["operation_id"]),
      do: {:ok, nil, nil},
      else: {:error, :invalid_payload}
  end
end
