# `FUZZ_SEED` fixes the seed of the `:fuzz` property tests (see test/fuzz); `mix test --seed`
# wins over it.
seed = if env = System.get_env("FUZZ_SEED"), do: [seed: String.to_integer(env)], else: []

ExUnit.start([assert_receive_timeout: 5_000, exclude: [:cluster, :fuzz]] ++ seed)
Ecto.Adapters.SQL.Sandbox.mode(Narada.Repo, :manual)
