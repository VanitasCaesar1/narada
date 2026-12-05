import Config

# Prefer DATABASE_URL; else PG* env vars. No credential or remote host defaults live in source.
database_url = System.get_env("DATABASE_URL")

repo_config =
  if database_url do
    [
      url: database_url,
      stacktrace: true,
      show_sensitive_data_on_connection_error: true,
      pool_size: 10
    ]
  else
    # Set DATABASE_URL (or PGHOST/PGPASSWORD) to reach a dev database; credentials come from the environment only.
    [
      username: System.get_env("PGUSER", "postgres"),
      password: System.get_env("PGPASSWORD"),
      hostname: System.get_env("PGHOST", "localhost"),
      port: String.to_integer(System.get_env("PGPORT", "5432")),
      database: System.get_env("PGDATABASE", "narada_dev"),
      ssl: false,
      stacktrace: true,
      show_sensitive_data_on_connection_error: true,
      pool_size: 10
    ]
  end

config :narada, Narada.Repo, repo_config

config :narada, NaradaWeb.Endpoint,
  http: [ip: {127, 0, 0, 1}],
  check_origin: false,
  code_reloader: true,
  debug_errors: true,
  secret_key_base: "iY6E0d8zuoydhvX5AsHalJB/xDP4SyDzftVQN3elvER36GDz7NPEgYMb3945DwwY",
  watchers: []

config :narada, dev_routes: true

# Dev auth: hs256 with a throwaway secret (at least 32 bytes). Never use it in prod.
config :narada, Narada.Auth,
  mode: :hs256,
  audiences: [],
  hs256: [
    secret: "dev-only-hs256-secret-change-me-0123456789",
    issuer: nil
  ]

config :logger, :default_formatter, format: "[$level] $message\n"

config :phoenix, :stacktrace_depth, 20
config :phoenix, :plug_init_mode, :runtime

config :libcluster, topologies: []
