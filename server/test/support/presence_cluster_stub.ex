defmodule Narada.PresenceClusterStub do
  @moduledoc """
  Runs on the `:peer` nodes of `presence_cluster_test.exs`: starts the presence stack without
  a database and stubs the two lookups the dispatcher would make against it.
  """

  @viewer "cluster-viewer"

  def viewer, do: @viewer

  @doc "The users who may see `user_id`: one fixed viewer."
  def viewer_ids(_user_id), do: [@viewer]

  @doc "A fixed status."
  def status(_user_id), do: %{status: "online", intent: "online", version: 0}

  @doc "Starts PubSub, the endpoint (no server), Presence and the dispatcher on this node."
  def start_stack(endpoint_config) do
    for app <- [:telemetry, :phoenix_pubsub, :jason, :plug, :phoenix] do
      {:ok, _} = Application.ensure_all_started(app)
    end

    Application.put_env(:narada, NaradaWeb.Endpoint, endpoint_config)

    children = [
      {Phoenix.PubSub, name: Narada.PubSub},
      NaradaWeb.Endpoint,
      NaradaWeb.Presence,
      {Narada.Presence.Dispatcher,
       viewer_ids: &__MODULE__.viewer_ids/1, status: &__MODULE__.status/1}
    ]

    {:ok, pid} = Supervisor.start_link(children, strategy: :one_for_one)
    Process.unlink(pid)
    :ok
  end

  @doc "Forwards every `presence.updated` for `topic` on this node to `test_pid`."
  def collect(test_pid, topic) do
    me = self()

    pid =
      spawn(fn ->
        :ok = Phoenix.PubSub.subscribe(Narada.PubSub, topic)
        send(me, :subscribed)
        forward(test_pid)
      end)

    receive do
      :subscribed -> {:ok, pid}
    after
      5_000 -> {:error, :timeout}
    end
  end

  defp forward(test_pid) do
    receive do
      %Phoenix.Socket.Broadcast{event: "presence.updated", payload: payload} ->
        send(test_pid, {:presence_updated, node(), payload})
    end

    forward(test_pid)
  end

  @doc "Tracks the calling node's own process for `user_id` in the device presence topic."
  def track(user_id) do
    pid = spawn(fn -> Process.sleep(:infinity) end)

    {:ok, _} =
      NaradaWeb.Presence.track(pid, Narada.Presence.device_topic(), user_id, %{
        device_id: "cluster-device",
        activity: "active",
        at: 1
      })

    :ok
  end
end
