defmodule Narada.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    :narada |> Application.get_env(Narada.Policy, []) |> Narada.Policy.validate_config!()

    NaradaWeb.Plugs.AdminAuth.warn_if_unconfigured()

    topologies = Application.get_env(:libcluster, :topologies, [])

    children =
      Narada.Auth.children() ++
        Narada.Storage.Memory.children() ++
        [
          NaradaWeb.Telemetry,
          Narada.Repo,
          {Oban, Application.fetch_env!(:narada, Oban)},
          {Phoenix.PubSub, name: Narada.PubSub},
          Narada.RateLimit,
          NaradaWeb.Presence,
          Narada.Presence.Dispatcher
        ] ++
        libcluster_child(topologies) ++
        [NaradaWeb.Endpoint]

    opts = [strategy: :one_for_one, name: Narada.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # ponytail: empty topologies = single-node noop; set gossip or dns via NARADA_CLUSTER_STRATEGY
  defp libcluster_child([]), do: []

  defp libcluster_child(topologies),
    do: [{Cluster.Supervisor, [topologies, [name: Narada.ClusterSupervisor]]}]

  @impl true
  def config_change(changed, _new, removed) do
    NaradaWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
