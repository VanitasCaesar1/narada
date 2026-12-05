import Config

database_url = System.get_env("TEST_DATABASE_URL")

if database_url do
  database_name = database_url |> URI.parse() |> Map.get(:path, "") |> String.trim_leading("/")

  unless String.contains?(database_name, "_test") do
    raise "TEST_DATABASE_URL must point to a database whose name contains _test"
  end
end

repo_config =
  if database_url do
    [
      url: database_url,
      pool: Ecto.Adapters.SQL.Sandbox,
      pool_size: System.schedulers_online() * 2,
      queue_target: 1_000,
      queue_interval: 5_000
    ]
  else
    # Safe local-only default. Never inherit application DATABASE_URL or remote credentials.
    [
      username: System.get_env("TEST_PGUSER", "postgres"),
      password: System.get_env("TEST_PGPASSWORD", "postgres"),
      hostname: System.get_env("TEST_PGHOST", "localhost"),
      port: String.to_integer(System.get_env("TEST_PGPORT", "5432")),
      database: "narada_test#{System.get_env("MIX_TEST_PARTITION")}",
      ssl: false,
      pool: Ecto.Adapters.SQL.Sandbox,
      pool_size: System.schedulers_online() * 2,
      queue_target: 1_000,
      queue_interval: 5_000
    ]
  end

config :narada, Narada.Repo, repo_config

config :narada, NaradaWeb.Endpoint,
  url: [host: "chat.narada.test", port: 443, scheme: "https"],
  http: [ip: {127, 0, 0, 1}, port: 4002],
  secret_key_base: "faFaeIl7o9J577YsMFp0FNFvTIDv4U2E4YOGNjyfo9bhgdQqflxEE/FhK80KwOqY",
  server: false

config :logger, level: :warning
config :phoenix, :plug_init_mode, :runtime
config :phoenix, sort_verified_routes_query_params: true

config :libcluster, topologies: []

config :narada, Oban,
  testing: :manual,
  queues: false,
  plugins: false

# Test auth: hs256 with a test secret.
config :narada, Narada.Auth,
  mode: :hs256,
  audiences: ["narada-test"],
  hs256: [
    secret: "test-hs256-secret-with-at-least-32-bytes",
    issuer: "narada-test"
  ],
  oidc: [
    issuer: "https://idp.example.com",
    algorithms: ["RS256", "ES256"]
  ]

# Test admin API: key id "test-key" with the key "test-admin-key". Tests that need
# other values put them into this environment.
config :narada, :admin,
  keys: [
    {"test-key", Base.encode16(:crypto.hash(:sha256, "test-admin-key"), case: :lower)}
  ],
  token_mint: false

# Test storage: the Memory adapter. The S3 settings and the Req.Test plug serve the
# S3 adapter's own tests, which call it directly.
config :narada, Narada.Storage, adapter: Narada.Storage.Memory, prefix: ""

config :narada, Narada.Storage.S3,
  endpoint: "http://minio.internal:9000",
  public_endpoint: "https://files.narada.test",
  region: "test-region-1",
  bucket: "narada-test",
  access_key_id: "test-access-key",
  secret_access_key: "test-secret-key",
  force_path_style: true,
  req_options: [plug: {Req.Test, Narada.Storage.S3}]
