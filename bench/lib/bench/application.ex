defmodule Bench.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    children = [
      Bench.Metrics,
      {Finch, name: Bench.Finch, pools: %{default: [size: 200, count: 4]}},
      {Registry, keys: :unique, name: Bench.Registry},
      {Task.Supervisor, name: Bench.TaskSupervisor},
      {DynamicSupervisor,
       name: Bench.ClientSupervisor, strategy: :one_for_one, max_children: :infinity},
      Bench.Sampler
    ]

    Supervisor.start_link(children, strategy: :one_for_one, name: Bench.Supervisor)
  end
end
