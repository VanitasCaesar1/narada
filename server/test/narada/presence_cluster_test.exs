defmodule Narada.PresenceClusterTest do
  # Runs only through `elixir --sname ci -S mix test --only cluster`: it needs a distributed
  # node to start `:peer` nodes from.
  use ExUnit.Case, async: false

  alias Narada.PresenceClusterStub, as: Stub

  @moduletag :cluster

  setup do
    unless Node.alive?(),
      do: flunk("run this test with `elixir --sname ci -S mix test --only cluster`")

    config = Application.get_env(:narada, NaradaWeb.Endpoint)

    nodes =
      for _ <- 1..2 do
        {:ok, peer, node} = :peer.start_link(%{name: :peer.random_name()})
        on_exit(fn -> catch_exit(:peer.stop(peer)) end)
        :ok = :rpc.call(node, :code, :add_paths, [:code.get_path()])
        :ok = :rpc.call(node, Stub, :start_stack, [config])
        node
      end

    [a, b] = nodes
    true = :rpc.call(a, Node, :connect, [b])
    %{nodes: nodes}
  end

  test "one track gives every node's subscriber exactly one presence.updated", %{nodes: nodes} do
    topic = "presence:" <> Stub.viewer()

    for node <- nodes do
      assert {:ok, _pid} = :rpc.call(node, Stub, :collect, [self(), topic])
    end

    # A UUID: the test node is in the mesh too, and its own dispatcher looks the user up.
    user_id = Ecto.UUID.generate()
    [a, _b] = nodes
    :ok = :rpc.call(a, Stub, :track, [user_id])

    for node <- nodes do
      assert_receive {:presence_updated, ^node, %{user_id: ^user_id, status: "online"}},
                     10_000
    end

    refute_receive {:presence_updated, _node, _payload}, 1_500
  end
end
