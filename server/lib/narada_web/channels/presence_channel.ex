defmodule NaradaWeb.PresenceChannel do
  use NaradaWeb, :channel

  alias Narada.Presence, as: AccountPresence
  alias NaradaWeb.{ErrorJSON, PresenceJSON}
  alias NaradaWeb.Presence, as: DevicePresence

  @impl true
  def join("presence:" <> user_id, payload, socket) when is_map(payload) do
    with true <- user_id == socket.assigns.user_id || {:error, :forbidden},
         {:ok, device_id} <- device_id(payload["device_id"]),
         {:ok, activity} <- activity(payload["activity"]),
         {:ok, users} <- AccountPresence.query(user_id, initial_user_ids(payload)),
         {:ok, own_intent} <- AccountPresence.fetch_intent(user_id) do
      send(self(), :after_join)

      socket =
        socket
        |> assign(:device_id, device_id)
        |> assign(:activity, activity)

      {:ok,
       PresenceJSON.join_reply(%{
         intent: own_intent.intent,
         version: own_intent.version,
         users: users
       }), socket}
    else
      {:error, reason} -> {:error, ErrorJSON.from_reason(reason)}
    end
  end

  def join(_topic, _payload, _socket), do: {:error, ErrorJSON.from_reason(:invalid_payload)}

  @impl true
  def handle_info(:after_join, socket) do
    {:ok, _} =
      DevicePresence.track(
        self(),
        AccountPresence.device_topic(),
        socket.assigns.user_id,
        %{
          device_id: socket.assigns.device_id,
          activity: socket.assigns.activity,
          at: System.system_time(:second)
        }
      )

    {:noreply, socket}
  end

  @impl true
  def handle_in("query", %{"user_ids" => user_ids}, socket) do
    case AccountPresence.query(socket.assigns.user_id, user_ids) do
      {:ok, users} -> {:reply, {:ok, PresenceJSON.query_reply(users)}, socket}
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("query", _payload, socket), do: error_reply(:invalid_user_ids, socket)

  def handle_in("intent:set", %{"intent" => intent, "version" => version}, socket) do
    case AccountPresence.upsert_intent(socket.assigns.user_id, intent, version) do
      {:ok, updated} ->
        status = AccountPresence.status(socket.assigns.user_id).status

        {:reply, {:ok, PresenceJSON.intent_reply(updated, status)}, socket}

      {:error, reason} ->
        error_reply(reason, socket)
    end
  end

  def handle_in("intent:set", _payload, socket), do: error_reply(:invalid_payload, socket)

  def handle_in("activity:set", %{"activity" => activity}, socket) do
    with {:ok, activity} <- activity(activity),
         {:ok, _} <-
           DevicePresence.update(
             self(),
             AccountPresence.device_topic(),
             socket.assigns.user_id,
             fn meta ->
               meta
               |> Map.put(:activity, activity)
               |> Map.put(:at, System.system_time(:second))
             end
           ) do
      status = AccountPresence.status(socket.assigns.user_id).status

      {:reply, {:ok, PresenceJSON.activity_reply(activity, status)},
       assign(socket, :activity, activity)}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  def handle_in("activity:set", _payload, socket), do: error_reply(:invalid_payload, socket)

  defp initial_user_ids(payload),
    do: Map.get(payload, "watch", Map.get(payload, "user_ids", []))

  defp device_id(value) when is_binary(value) and byte_size(value) in 1..128,
    do: {:ok, value}

  defp device_id(_value), do: {:error, :invalid_device_id}

  defp activity(value) do
    if AccountPresence.valid_activity?(value),
      do: {:ok, value},
      else: {:error, :invalid_activity}
  end

  defp error_reply(reason, socket),
    do: {:reply, {:error, ErrorJSON.from_reason(reason)}, socket}
end
