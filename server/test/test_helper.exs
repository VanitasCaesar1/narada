ExUnit.start(assert_receive_timeout: 5_000, exclude: [:cluster])
Ecto.Adapters.SQL.Sandbox.mode(Narada.Repo, :manual)
