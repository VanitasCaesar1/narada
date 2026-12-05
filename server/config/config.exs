# This file is responsible for configuring your application
# and its dependencies with the aid of the Config module.
#
# This configuration file is loaded before any dependency and
# is restricted to this project.

# General application configuration
import Config

config :narada,
  ecto_repos: [Narada.Repo],
  generators: [timestamp_type: :utc_datetime_usec, binary_id: true]

# Leeway on exp and nbf for oidc access tokens, matching Narada.Auth (30 seconds).
config :oidcc, max_clock_skew: 30

config :narada, Oban,
  repo: Narada.Repo,
  queues: [
    ledger_events: 5,
    notifications: 5,
    attachment_maintenance: 1,
    sync_maintenance: 1
  ],
  plugins: [
    {Oban.Plugins.Pruner, max_age: 7 * 24 * 60 * 60},
    {Oban.Plugins.Cron,
     crontab: [
       {"37 * * * *", Narada.Attachments.CleanupWorker},
       {"23 3 * * *", Narada.Sync.PruneWorker}
     ]}
  ]

config :narada,
  attachment_retention_days: nil,
  push_adapter: Narada.Push.Noop,
  force_ssl: false

# Configure the endpoint
config :narada, NaradaWeb.Endpoint,
  url: [host: "localhost"],
  adapter: Bandit.PhoenixAdapter,
  render_errors: [
    formats: [json: NaradaWeb.ErrorJSON],
    layout: false
  ],
  pubsub_server: Narada.PubSub,
  live_view: [signing_salt: "W0MRjzE0"]

# Configure Elixir's Logger
config :logger, :default_formatter,
  format: "$time $metadata[$level] $message\n",
  metadata: [:request_id, :admin_key_id]

# Use Jason for JSON parsing in Phoenix
config :phoenix, :json_library, Jason
config :phoenix, :filter_parameters, ["token", "ticket", "body", "custom"]

# Import environment specific config. This must remain at the bottom
# of this file so it overrides the configuration defined above.
import_config "#{config_env()}.exs"
