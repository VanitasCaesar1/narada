import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/narada start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :narada, NaradaWeb.Endpoint, server: true
end

config :narada,
  attachment_retention_days:
    Narada.Config.retention_days!(System.get_env("NARADA_ATTACHMENT_RETENTION_DAYS"))

# Operator limits. Unset variables leave the defaults in Narada.Limits.
config :narada, :uploads,
  max_bytes: Narada.Config.upload_max_bytes!(System.get_env("NARADA_UPLOAD_MAX_BYTES")),
  allowed_types:
    Narada.Config.upload_allowed_types!(System.get_env("NARADA_UPLOAD_ALLOWED_TYPES"))

config :narada, Narada.RateLimit,
  limits:
    for(
      action <- Narada.Limits.rate_limit_actions(),
      limit =
        Narada.Config.rate_limit!(
          action,
          System.get_env("NARADA_RATE_LIMIT_" <> (action |> Atom.to_string() |> String.upcase()))
        ),
      into: %{},
      do: {action, limit}
    )

config :narada, :bench_metrics, Narada.Config.bench_metrics!(System.get_env())

config :narada, NaradaWeb.Endpoint,
  http: [port: String.to_integer(System.get_env("PORT", "4000"))]

# Storage: S3 when NARADA_S3_BUCKET is set, otherwise none. Test uses the Memory
# adapter from config/test.exs.
if config_env() != :test do
  case Narada.Config.storage!(System.get_env()) do
    nil ->
      config :narada, Narada.Storage, adapter: nil

    storage ->
      config :narada, Narada.Storage, adapter: storage[:adapter], prefix: storage[:prefix]
      config :narada, Narada.Storage.S3, storage[:s3]
  end
end

if config_env() == :prod do
  database_url =
    System.get_env("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :narada, Narada.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    # For machines with several cores, consider starting multiple pools of `pool_size`
    # pool_count: 4,
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    System.get_env("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host =
    System.get_env("PHX_HOST") ||
      raise """
      environment variable PHX_HOST is missing.
      Set it to the public host name, for example chat.example.com
      """

  public_url = URI.parse(System.get_env("NARADA_PUBLIC_URL") || "https://#{host}")

  unless public_url.scheme in ["http", "https"] and is_binary(public_url.host) do
    raise "environment variable NARADA_PUBLIC_URL must be an http(s) URL, for example https://chat.example.com"
  end

  # Always allow the public host itself: WebSocket clients served from PHX_HOST
  # send it as their Origin.
  host_origins = ["https://#{host}", "//#{host}"]

  config :narada, :force_ssl, System.get_env("NARADA_FORCE_SSL") != "false"

  allowed_origins =
    System.get_env("NARADA_ALLOWED_ORIGINS", "")
    |> String.split(",", trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))

  config :narada, :allowed_origins, allowed_origins

  check_origin =
    case System.get_env("NARADA_CHECK_ORIGIN") do
      "false" ->
        false

      nil ->
        Enum.uniq(allowed_origins ++ host_origins)

      raw ->
        raw
        |> String.split(",", trim: true)
        |> Enum.map(&String.trim/1)
        |> Kernel.++(host_origins)
        |> Enum.uniq()
    end

  # libcluster is the only clustering mechanism. The default is none: a public
  # image shares one release cookie, so a single node must not try to cluster.
  config :libcluster,
    topologies:
      Narada.Config.cluster_strategy!(%{
        "NARADA_CLUSTER_STRATEGY" => System.get_env("NARADA_CLUSTER_STRATEGY"),
        "NARADA_CLUSTER_DNS_QUERY" => System.get_env("NARADA_CLUSTER_DNS_QUERY")
      })

  auth = Narada.Config.auth!(System.get_env())

  config :narada, Narada.Auth, auth

  config :narada, :admin,
    keys: Narada.Config.admin_api_keys!(System.get_env("NARADA_ADMIN_API_KEYS")),
    token_mint: Narada.Config.token_mint!(System.get_env("NARADA_ADMIN_TOKEN_MINT"), auth[:mode])

  config :narada, NaradaWeb.Endpoint,
    url: [host: public_url.host, port: public_url.port, scheme: public_url.scheme],
    http: [
      # Enable IPv6 and bind on all interfaces.
      # Set it to  {0, 0, 0, 0, 0, 0, 0, 1} for local network only access.
      # See the documentation on https://bandit.hexdocs.pm/Bandit.html#t:options/0
      # for details about using IPv6 vs IPv4 and loopback vs public addresses.
      ip: {0, 0, 0, 0, 0, 0, 0, 0}
    ],
    secret_key_base: secret_key_base,
    check_origin: check_origin

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :narada, NaradaWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://plug.hexdocs.pm/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :narada, NaradaWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.
end
