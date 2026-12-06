defmodule Bench do
  @moduledoc """
  The Narada load harness: real WebSocket connections (Phoenix V2 frames) and real HTTP
  requests against a running server, one Elixir process per simulated user.

  Run it with `mix bench.run`; `bench/README.md` explains the setup and how to read the report.
  The modules:

    * `Bench.Options`: the options, the scenario defaults and how they scale.
    * `Bench.RoomMix`: how users are split into rooms.
    * `Bench.Setup`: creates users, rooms and tokens through the admin API.
    * `Bench.Client`: one simulated user (ticket, socket, joins, heartbeats, receipts, typing).
    * `Bench.Sender`: holds the HTTP send rate.
    * `Bench.Scenarios.*`: the four scenarios.
    * `Bench.Stats`: percentiles and the send-to-receive samples.
    * `Bench.Report`: merges everything into the JSON report.
  """
end
