defmodule NaradaWeb.PresenceChannel do
  use NaradaWeb, :channel

  alias Narada.Presence, as: AccountPresence
  alias NaradaWeb.{ErrorJSON, Params, PresenceJSON, Realtime}
  alias NaradaWeb.Presence, as: DevicePresence

  @client_events Realtime.client_events()["presence"]

  # All presence events share one class. A limited event gets `rate_limited`.
  @event_classes %{"query" => :presence, "intent:set" => :presence, "activity:set" => :presence}

  @doc "Maps every client event this channel handles to its rate limit class."
  @spec event_classes() :: %{String.t() => atom()}
  def event_classes, do: @event_classes

  @impl true
  def join("presence:" <> user_id, payload, socket) when is_map(payload) do
    with true <- user_id == socket.assigns.user_id || {:error, :forbidden},
         {:ok, activity} <- activity(payload),
         {:ok, users} <- AccountPresence.query(user_id, Map.get(payload, "user_ids", [])),
         {:ok, own_intent} <- AccountPresence.fetch_intent(user_id) do
      send(self(), :after_join)

      {:ok,
       PresenceJSON.join_reply(%{
         intent: own_intent.intent,
         version: own_intent.version,
         users: users
       }), assign(socket, :activity, activity)}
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
  def handle_in(event, payload, socket) do
    case NaradaWeb.RateLimitClasses.check_event(@event_classes, event, socket.assigns.user_id) do
      :ok -> run(event, payload, socket)
      {:error, :rate_limited} -> error_reply(:rate_limited, socket)
    end
  end

  defp run("query", payload, socket) when is_map(payload) do
    case AccountPresence.query(socket.assigns.user_id, Map.get(payload, "user_ids")) do
      {:ok, users} -> {:reply, {:ok, PresenceJSON.query_reply(users)}, socket}
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("intent:set", payload, socket) when is_map(payload) do
    with {:ok, intent} <-
           Params.fetch(payload, "intent", {:enum, AccountPresence.intents()},
             required: true,
             reason: :invalid_intent
           ),
         {:ok, version} <-
           Params.fetch(payload, "version", :non_neg_integer,
             required: true,
             reason: :invalid_version
           ),
         {:ok, updated} <- AccountPresence.upsert_intent(socket.assigns.user_id, intent, version) do
      status = AccountPresence.status(socket.assigns.user_id).status
      {:reply, {:ok, PresenceJSON.intent_reply(updated, status)}, socket}
    else
      {:error, reason} -> error_reply(reason, socket)
    end
  end

  defp run("activity:set", payload, socket) when is_map(payload) do
    with {:ok, activity} <- activity(payload),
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

  defp run(event, _payload, socket) when event in @client_events,
    do: error_reply(:invalid_payload, socket)

  defp run(_event, _payload, socket), do: error_reply(:unknown_event, socket)

  defp activity(payload),
    do:
      Params.fetch(payload, "activity", {:enum, AccountPresence.activities()},
        required: true,
        reason: :invalid_activity
      )

  defp error_reply(reason, socket),
    do: {:reply, {:error, ErrorJSON.from_reason(reason)}, socket}
end
