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
        bench_metrics_child() ++
        libcluster_child(topologies) ++
        [NaradaWeb.Endpoint]

    opts = [strategy: :one_for_one, name: Narada.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Benchmark metrics log only when NARADA_BENCH_METRICS=true.
  defp bench_metrics_child do
    if Application.get_env(:narada, :bench_metrics, false), do: [Narada.BenchMetrics], else: []
  end

  # Empty topologies mean a single node; NARADA_CLUSTER_STRATEGY selects gossip or dns.
  defp libcluster_child([]), do: []

  defp libcluster_child(topologies),
    do: [{Cluster.Supervisor, [topologies, [name: Narada.ClusterSupervisor]]}]

  @impl true
  def config_change(changed, _new, removed) do
    NaradaWeb.Endpoint.config_change(changed, removed)
    :ok
  end
end
