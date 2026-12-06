defmodule Narada.Presence.Dispatcher do
  use GenServer

  alias Narada.Chat
  alias Narada.Presence
  alias NaradaWeb.{Endpoint, PresenceJSON}

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(_opts) do
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Presence.device_topic())
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Presence.events_topic())
    {:ok, nil}
  end

  @impl true
  def handle_info(
        %Phoenix.Socket.Broadcast{event: "presence_diff", payload: payload},
        state
      ) do
    payload
    |> changed_user_ids()
    |> Enum.each(&safe_broadcast_update/1)

    {:noreply, state}
  end

  def handle_info({:presence_intent_updated, user_id}, state) do
    safe_broadcast_update(user_id)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp safe_broadcast_update(user_id) do
    broadcast_update(user_id)
  rescue
    DBConnection.OwnershipError -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp broadcast_update(user_id) do
    payload = PresenceJSON.updated(user_id, Presence.status(user_id))

    user_id
    |> Chat.presence_viewer_ids()
    |> Enum.concat([user_id])
    |> Enum.uniq()
    |> Enum.each(fn viewer_id ->
      Endpoint.broadcast("presence:#{viewer_id}", "presence.updated", payload)
    end)
  end

  defp changed_user_ids(payload) do
    joins = Map.get(payload, :joins) || Map.get(payload, "joins") || %{}
    leaves = Map.get(payload, :leaves) || Map.get(payload, "leaves") || %{}
    Enum.uniq(Map.keys(joins) ++ Map.keys(leaves))
  end
end
