defmodule Narada.Presence.Dispatcher do
  use GenServer

  alias Narada.Chat
  alias Narada.Presence
  alias NaradaWeb.Realtime

  @moduledoc """
  Turns presence changes into `presence.updated` pushes.

  Every node runs one dispatcher. Each node's `Phoenix.Presence` delivers `presence_diff` to
  its local subscribers and intent changes reach every dispatcher through `PubSub`, so each
  dispatcher sends to its own node's sockets only (`Endpoint.local_broadcast/3`, through
  `Realtime.presence_updated/2`); a cluster-wide send would multiply every notice by the
  node count.

  Options: `viewer_ids` (a function from a user id to the ids of the users who may see it,
  default `Narada.Chat.presence_viewer_ids/1`) and `status` (a function from a user id to its
  status map, default `Narada.Presence.status/1`). A test can stub both to run without a
  database.
  """

  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @impl true
  def init(opts) do
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Presence.device_topic())
    :ok = Phoenix.PubSub.subscribe(Narada.PubSub, Presence.events_topic())

    {:ok,
     %{
       viewer_ids: Keyword.get(opts, :viewer_ids, &Chat.presence_viewer_ids/1),
       status: Keyword.get(opts, :status, &Presence.status/1)
     }}
  end

  @impl true
  def handle_info(
        %Phoenix.Socket.Broadcast{event: "presence_diff", payload: payload},
        state
      ) do
    payload
    |> changed_user_ids()
    |> Enum.each(&safe_broadcast_update(&1, state))

    {:noreply, state}
  end

  def handle_info({:presence_intent_updated, user_id}, state) do
    safe_broadcast_update(user_id, state)
    {:noreply, state}
  end

  def handle_info(_message, state), do: {:noreply, state}

  defp safe_broadcast_update(user_id, state) do
    broadcast_update(user_id, state)
  rescue
    DBConnection.OwnershipError -> :ok
  catch
    :exit, _reason -> :ok
  end

  defp broadcast_update(user_id, %{viewer_ids: viewer_ids, status: status}) do
    status = status.(user_id) |> Map.put(:user_id, user_id)

    user_id
    |> viewer_ids.()
    |> Enum.concat([user_id])
    |> Enum.uniq()
    |> Enum.each(&Realtime.presence_updated(&1, status))
  end

  defp changed_user_ids(payload) do
    joins = Map.get(payload, :joins) || Map.get(payload, "joins") || %{}
    leaves = Map.get(payload, :leaves) || Map.get(payload, "leaves") || %{}
    Enum.uniq(Map.keys(joins) ++ Map.keys(leaves))
  end
end
