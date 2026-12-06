defmodule Narada.Config do
  @moduledoc """
  Environment parsing functions called from `config/runtime.exs`.

  Each function takes the raw environment value, so it can be tested without
  touching the process environment.
  """

  @doc """
  Parses `NARADA_ATTACHMENT_RETENTION_DAYS`.

  Unset or empty gives `nil` (attachments are `permanent`). A positive integer
  gives that many days (attachments are `expiring`). Anything else raises.
  """
  def retention_days!(nil), do: nil
  def retention_days!(""), do: nil

  def retention_days!(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {days, ""} when days > 0 ->
        days

      _ ->
        raise "environment variable NARADA_ATTACHMENT_RETENTION_DAYS must be a positive integer, got: #{inspect(value)}"
    end
  end

  @max_upload_bytes 5_368_709_120
  @max_rate_limit 10_000
  @rate_limit_actions Narada.Limits.rate_limit_actions()

  @doc """
  Parses `NARADA_UPLOAD_MAX_BYTES`: an integer from 1 to #{@max_upload_bytes} (the largest
  single presigned PUT). Unset or empty gives `nil` (the default). Anything else raises.
  """
  def upload_max_bytes!(value) when value in [nil, ""], do: nil

  def upload_max_bytes!(value) when is_binary(value) do
    case Integer.parse(String.trim(value)) do
      {bytes, ""} when bytes in 1..@max_upload_bytes ->
        bytes

      _ ->
        raise "NARADA_UPLOAD_MAX_BYTES must be an integer from 1 to #{@max_upload_bytes}, got: #{inspect(value)}"
    end
  end

  @doc """
  Parses `NARADA_UPLOAD_ALLOWED_TYPES`: `*` alone (any type, as `["*"]`), or comma-separated
  `type/subtype` values, trimmed and lower-cased, without wildcards or parameters. Unset or
  empty gives `nil` (the built-in list). Anything else raises.
  """
  def upload_allowed_types!(value) when value in [nil, ""], do: nil

  def upload_allowed_types!(value) when is_binary(value) do
    case String.trim(value) do
      "" ->
        nil

      "*" ->
        ["*"]

      trimmed ->
        types =
          trimmed
          |> String.split(",")
          |> Enum.map(&(&1 |> String.trim() |> String.downcase()))
          |> Enum.reject(&(&1 == ""))
          |> Enum.uniq()

        if types != [] and Enum.all?(types, &Narada.Media.valid_content_type?/1),
          do: types,
          else:
            raise(
              "NARADA_UPLOAD_ALLOWED_TYPES must be * or comma-separated type/subtype values " <>
                "without wildcards or parameters, got: #{inspect(value)}"
            )
    end
  end

  @doc """
  Parses `NARADA_RATE_LIMIT_<ACTION>` for `action`, one of `Narada.Limits.rate_limit_actions/0`
  (`:send`, `:reaction`, `:upload`, `:typing`, `:read`, `:write`, `:sync`, `:socket_ticket`,
  `:receipt` or `:presence`): requests per minute, an integer from 0 to #{@max_rate_limit}, where `0` turns
  the limit off. Unset or empty gives `nil` (the default). Anything else raises.
  """
  def rate_limit!(action, value) when action in @rate_limit_actions do
    name = "NARADA_RATE_LIMIT_" <> (action |> Atom.to_string() |> String.upcase())

    case value do
      v when v in [nil, ""] ->
        nil

      v when is_binary(v) ->
        case Integer.parse(String.trim(v)) do
          {limit, ""} when limit in 0..@max_rate_limit ->
            limit

          _ ->
            raise "#{name} must be an integer from 0 to #{@max_rate_limit}, got: #{inspect(v)}"
        end
    end
  end

  @doc """
  Parses `NARADA_ADMIN_API_KEYS`: `<id>:<sha256hex>[,<id>:<sha256hex>...]`.

  Unset or empty gives `[]` (the admin API answers 401 to every request). Returns
  `[{id, hash}]` with each hash lowercased. A malformed entry, a hash that is not
  64 hex characters, or a repeated id raises.
  """
  def admin_api_keys!(value) when value in [nil, ""], do: []

  def admin_api_keys!(value) when is_binary(value) do
    keys =
      value
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.map(&admin_key!/1)

    ids = Enum.map(keys, &elem(&1, 0))

    if length(Enum.uniq(ids)) != length(ids),
      do: raise("NARADA_ADMIN_API_KEYS lists a key id twice")

    keys
  end

  defp admin_key!(entry) do
    case String.split(entry, ":") do
      [id, hash] when id != "" ->
        if Regex.match?(~r/\A[A-Za-z0-9._-]+\z/, id) and
             Regex.match?(~r/\A[0-9a-fA-F]{64}\z/, hash),
           do: {id, String.downcase(hash)},
           else: bad_admin_keys!(entry)

      _ ->
        bad_admin_keys!(entry)
    end
  end

  defp bad_admin_keys!(_entry),
    do:
      raise(
        "NARADA_ADMIN_API_KEYS must be <id>:<sha256 hex> entries separated by commas, " <>
          "with ids of [A-Za-z0-9._-] and 64-character hex hashes"
      )

  @doc """
  Parses `NARADA_ADMIN_TOKEN_MINT` for the given auth mode (`:hs256` or `:oidc`).

  Unset, empty or `false` gives `false`; `true` gives `true`. `true` in oidc mode
  raises, because the mint signs hs256 tokens only. Anything else raises.
  """
  def token_mint!(value, mode) when value in [nil, "", "false"] and mode in [:hs256, :oidc],
    do: false

  def token_mint!("true", :hs256), do: true

  def token_mint!("true", :oidc),
    do: raise("NARADA_ADMIN_TOKEN_MINT=true needs NARADA_AUTH_MODE=hs256")

  def token_mint!(other, _mode),
    do: raise("NARADA_ADMIN_TOKEN_MINT must be true or false, got: #{inspect(other)}")

  @min_secret_bytes 32
  @oidc_algorithms ~w(RS256 RS384 RS512 PS256 PS384 PS512 ES256 ES384 ES512 EdDSA)

  @doc """
  Builds the `Narada.Auth` config from the environment (a map of names to values).

  Reads `NARADA_AUTH_MODE` (`hs256` or `oidc`, required), `NARADA_JWT_AUDIENCES`,
  `NARADA_HS256_SECRET`, `NARADA_HS256_ISSUER`, `NARADA_OIDC_ISSUER` and
  `NARADA_OIDC_ALGORITHMS`. Raises on a missing or unknown mode, a secret under
  #{@min_secret_bytes} bytes, oidc without an issuer or audiences, and any
  algorithm outside the asymmetric allow-list in oidc mode (so never HS or `none`).
  """
  def auth!(env) when is_map(env) do
    audiences = list(env["NARADA_JWT_AUDIENCES"])

    case blank_to_nil(env["NARADA_AUTH_MODE"]) do
      "hs256" ->
        [
          mode: :hs256,
          audiences: audiences,
          hs256: [
            secret: hs256_secret!(env["NARADA_HS256_SECRET"]),
            issuer: blank_to_nil(env["NARADA_HS256_ISSUER"])
          ]
        ]

      "oidc" ->
        issuer =
          blank_to_nil(env["NARADA_OIDC_ISSUER"]) ||
            raise "environment variable NARADA_OIDC_ISSUER is required when NARADA_AUTH_MODE=oidc"

        if audiences == [],
          do:
            raise(
              "environment variable NARADA_JWT_AUDIENCES is required when NARADA_AUTH_MODE=oidc"
            )

        [
          mode: :oidc,
          audiences: audiences,
          oidc: [issuer: issuer, algorithms: algorithms!(env["NARADA_OIDC_ALGORITHMS"])]
        ]

      nil ->
        raise "environment variable NARADA_AUTH_MODE is required: hs256 or oidc"

      other ->
        raise "NARADA_AUTH_MODE must be hs256 or oidc, got: #{inspect(other)}"
    end
  end

  @doc """
  Parses the storage settings from the environment (a map of names to values).

  With `NARADA_S3_BUCKET` unset or empty it returns `nil` (no storage: uploads
  answer 503 `storage_not_configured`). With the bucket set it requires
  `NARADA_S3_ENDPOINT`, `NARADA_S3_REGION`, `NARADA_S3_ACCESS_KEY_ID` and
  `NARADA_S3_SECRET_ACCESS_KEY`, and raises if any is missing. Optional:
  `NARADA_S3_PUBLIC_ENDPOINT` (defaults to the endpoint), `NARADA_S3_FORCE_PATH_STYLE`
  (`true` or `false`, default false) and `NARADA_STORAGE_PREFIX` (default empty).

  Returns `[adapter: Narada.Storage.S3, prefix: prefix, s3: settings]`.
  """
  def storage!(env) when is_map(env) do
    case blank_to_nil(env["NARADA_S3_BUCKET"]) do
      nil ->
        nil

      bucket ->
        endpoint = endpoint!(env, "NARADA_S3_ENDPOINT", true)

        [
          adapter: Narada.Storage.S3,
          prefix: env["NARADA_STORAGE_PREFIX"] || "",
          s3: [
            bucket: bucket,
            endpoint: endpoint,
            public_endpoint: endpoint!(env, "NARADA_S3_PUBLIC_ENDPOINT", false) || endpoint,
            region: required!(env, "NARADA_S3_REGION"),
            access_key_id: required!(env, "NARADA_S3_ACCESS_KEY_ID"),
            secret_access_key: required!(env, "NARADA_S3_SECRET_ACCESS_KEY"),
            force_path_style: bool!(env, "NARADA_S3_FORCE_PATH_STYLE")
          ]
        ]
    end
  end

  @doc """
  Builds the libcluster topologies from `NARADA_CLUSTER_STRATEGY` (`none`, `gossip` or
  `dns`; unset or empty is `none`) and `NARADA_CLUSTER_DNS_QUERY` (required for `dns`).

  `dns` is libcluster's DNSPoll. Anything else raises.
  """
  def cluster_strategy!(env) when is_map(env) do
    case blank_to_nil(env["NARADA_CLUSTER_STRATEGY"]) do
      none when none in [nil, "none"] ->
        []

      "gossip" ->
        [narada: [strategy: Cluster.Strategy.Gossip]]

      "dns" ->
        query =
          blank_to_nil(env["NARADA_CLUSTER_DNS_QUERY"]) ||
            raise "environment variable NARADA_CLUSTER_DNS_QUERY is required when NARADA_CLUSTER_STRATEGY=dns"

        [
          narada: [
            strategy: Cluster.Strategy.DNSPoll,
            config: [polling_interval: 5_000, query: query, node_basename: "narada"]
          ]
        ]

      other ->
        raise "NARADA_CLUSTER_STRATEGY must be none, gossip or dns, got: #{inspect(other)}"
    end
  end

  @doc """
  Reads `NARADA_BENCH_METRICS`: `true` turns on the benchmark metrics logger. Off by default;
  anything but `true` or `false` raises.
  """
  @spec bench_metrics!(map()) :: boolean()
  def bench_metrics!(env) when is_map(env), do: bool!(env, "NARADA_BENCH_METRICS")

  defp required!(env, name) do
    blank_to_nil(env[name]) ||
      raise "environment variable #{name} is required when NARADA_S3_BUCKET is set"
  end

  defp endpoint!(env, name, required?) do
    value = if required?, do: required!(env, name), else: blank_to_nil(env[name])

    case value && URI.parse(value) do
      nil ->
        nil

      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        String.trim_trailing(value, "/")

      _ ->
        raise "#{name} must be an http or https URL, got: #{inspect(value)}"
    end
  end

  defp bool!(env, name) do
    case blank_to_nil(env[name]) do
      nil -> false
      "true" -> true
      "false" -> false
      other -> raise "#{name} must be true or false, got: #{inspect(other)}"
    end
  end

  defp hs256_secret!(secret) when is_binary(secret) and byte_size(secret) >= @min_secret_bytes,
    do: secret

  defp hs256_secret!(nil),
    do: raise("environment variable NARADA_HS256_SECRET is required when NARADA_AUTH_MODE=hs256")

  defp hs256_secret!(_),
    do: raise("NARADA_HS256_SECRET must be at least #{@min_secret_bytes} bytes")

  defp algorithms!(value) do
    case list(value) do
      [] ->
        ["RS256", "ES256"]

      algorithms ->
        Enum.each(algorithms, &algorithm!/1)
        algorithms
    end
  end

  defp algorithm!(alg) when alg in @oidc_algorithms, do: :ok

  defp algorithm!(alg) do
    raise "NARADA_OIDC_ALGORITHMS must list asymmetric algorithms only (#{Enum.join(@oidc_algorithms, ", ")}), got: #{inspect(alg)}"
  end

  defp list(nil), do: []

  defp list(value) when is_binary(value) do
    value |> String.split(",", trim: true) |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
  end

  defp blank_to_nil(nil), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end
end
