defmodule Narada.Auth do
  @moduledoc """
  Verifies bearer access tokens in one of two modes, set by `config :narada, Narada.Auth`.

    * `:hs256` - tokens signed with a shared secret (Joken and JOSE).
    * `:oidc` - JWT access tokens signed by an OpenID Connect issuer, validated
      with `oidcc`. Discovery and the JWKS are held by an
      `Oidcc.ProviderConfiguration.Worker` that retries on its own.

  Both modes require `sub` (1 to 255 bytes) and `exp`, allow 30 seconds of
  leeway on `exp`, `nbf` and `iat`, and reject an `iat` more than 30 seconds
  ahead. The user identity comes from `sub` only.
  """

  require Logger

  @leeway 30
  @max_subject_bytes 255

  # Registered name of the oidcc provider worker.
  @provider Narada.Auth.OIDC

  # At most one JWKS fetch for unknown kids per this many milliseconds.
  @refetch_ms 30_000
  @throttle_key {__MODULE__, :refetch}

  @doc "Child specs for the supervision tree: the oidcc provider worker in oidc mode."
  def children do
    config = config()
    if config[:mode] == :oidc, do: [provider_child_spec(config)], else: []
  end

  def provider_child_spec(config) do
    oidc = Keyword.fetch!(config, :oidc)

    {Oidcc.ProviderConfiguration.Worker,
     %{
       issuer: Keyword.fetch!(oidc, :issuer),
       name: @provider,
       backoff_type: :exponential,
       backoff_min: 1_000,
       backoff_max: 30_000,
       provider_configuration_opts: Keyword.get(oidc, :provider_opts, %{})
     }}
  end

  @doc false
  # Forgets the last unknown-kid fetch, so the next one is not throttled.
  def reset_refetch_throttle do
    :atomics.put(throttle(), 1, 0)
    :atomics.put(throttle(), 2, 0)
    :ok
  end

  @doc "Name under which the oidc provider worker is registered."
  def provider_name, do: @provider

  @doc """
  Verifies a bearer token and returns its claims.

  Errors: `:auth_unavailable` when oidc mode has no keys (the plug answers
  503); `:auth_not_configured`; `:missing_token`; otherwise a reason atom for
  a rejected token.
  """
  def verify_token(token) when is_binary(token) do
    config = config()

    case config[:mode] do
      :hs256 -> verify_hs256(token, config)
      :oidc -> verify_oidc(token, config)
      _ -> {:error, :auth_not_configured}
    end
  end

  def verify_token(_), do: {:error, :missing_token}

  @doc """
  The `users.issuer` for tokens verified in the current mode: the constant
  `"narada:hs256"` in hs256 mode, and the configured issuer without trailing
  slashes in oidc mode.
  """
  def user_issuer do
    config = config()

    case config[:mode] do
      :oidc ->
        config |> Keyword.get(:oidc, []) |> Keyword.fetch!(:issuer) |> String.trim_trailing("/")

      _ ->
        "narada:hs256"
    end
  end

  @doc "The configured auth mode, `:hs256` or `:oidc`."
  def mode, do: config()[:mode]

  @doc """
  Signs an hs256 access token for `attrs.subject` (hs256 mode only).

  Claims: `sub`, `iat`, `nbf` (equal to `iat`), `exp` (`iat` plus `attrs.ttl_seconds`)
  and a random `jti`; `iss` when `NARADA_HS256_ISSUER` is set; `aud` as the first
  configured audience when audiences are set; `name` and `picture` when given.
  Returns `{:ok, token, expires_at}` with `expires_at` a `DateTime`.
  """
  def mint_token(%{subject: subject, ttl_seconds: ttl} = attrs) do
    config = config()
    hs256 = config[:hs256] || []
    now = Joken.current_time()

    claims =
      %{
        "sub" => subject,
        "iat" => now,
        "nbf" => now,
        "exp" => now + ttl,
        "jti" => Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
      }
      |> put_claim("iss", blank_to_nil(hs256[:issuer]))
      |> put_claim("aud", config |> audiences() |> List.first())
      |> put_claim("name", Map.get(attrs, :name))
      |> put_claim("picture", Map.get(attrs, :picture))

    signer = Joken.Signer.create("HS256", hs256[:secret])
    {:ok, token, _claims} = Joken.encode_and_sign(claims, signer)
    {:ok, token, DateTime.from_unix!(now + ttl)}
  end

  defp put_claim(claims, _key, nil), do: claims
  defp put_claim(claims, key, value), do: Map.put(claims, key, value)

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value

  # hs256

  defp verify_hs256(token, config) do
    hs256 = config[:hs256] || []
    secret = hs256[:secret]

    if is_binary(secret) and secret != "" do
      signer = Joken.Signer.create("HS256", secret)

      with {:ok, claims} <- verify_signature(token, signer),
           :ok <- check_issuer(claims, hs256[:issuer]),
           :ok <- check_audience(claims, audiences(config)),
           :ok <- check_common(claims) do
        {:ok, claims}
      end
    else
      {:error, :auth_not_configured}
    end
  end

  defp verify_signature(token, signer) do
    case Joken.verify(token, signer) do
      {:ok, claims} -> {:ok, claims}
      {:error, _} -> {:error, :invalid_token}
    end
  rescue
    _ -> {:error, :invalid_token}
  end

  defp check_issuer(_claims, nil), do: :ok
  defp check_issuer(_claims, ""), do: :ok
  defp check_issuer(%{"iss" => issuer}, issuer), do: :ok
  defp check_issuer(_claims, _issuer), do: {:error, :invalid_issuer}

  defp check_audience(_claims, []), do: :ok

  defp check_audience(claims, audiences),
    do:
      if(audience_overlap(claims["aud"], audiences) == [],
        do: {:error, :invalid_audience},
        else: :ok
      )

  defp audience_overlap(aud, expected) when is_binary(aud),
    do: Enum.filter([aud], &(&1 in expected))

  defp audience_overlap(aud, expected) when is_list(aud),
    do: Enum.filter(aud, &(is_binary(&1) and &1 in expected))

  defp audience_overlap(_, _), do: []

  # oidc

  defp verify_oidc(token, config) do
    oidc = config[:oidc] || []
    audiences = audiences(config)
    algorithms = oidc[:algorithms] || ["RS256", "ES256"]

    with :ok <- oidc_configured(oidc[:issuer], audiences),
         {:ok, header} <- peek(Joken.peek_header(token)),
         :ok <- check_algorithm(header, algorithms),
         {:ok, unverified} <- peek(Joken.peek_claims(token)),
         {:ok, client_id} <- pick_audience(unverified, audiences),
         {:ok, context} <- client_context(client_id),
         {:ok, claims} <- validate_jwt(token, context, algorithms),
         :ok <- check_common(claims) do
      {:ok, claims}
    else
      {:error, :auth_unavailable} = error ->
        Logger.warning("auth_unavailable: no usable OIDC keys")
        error

      {:error, reason} when is_atom(reason) ->
        {:error, reason}

      _ ->
        {:error, :invalid_token}
    end
  end

  defp oidc_configured(issuer, audiences) when is_binary(issuer) and audiences != [], do: :ok
  defp oidc_configured(_issuer, _audiences), do: {:error, :auth_not_configured}

  defp peek({:ok, value}) when is_map(value), do: {:ok, value}
  defp peek(_), do: {:error, :invalid_token}

  defp check_algorithm(%{"alg" => alg}, algorithms) do
    if alg in algorithms, do: :ok, else: {:error, :invalid_algorithm}
  end

  defp check_algorithm(_header, _algorithms), do: {:error, :invalid_algorithm}

  # oidcc binds the token's audience to a client id, so hand it the first
  # audience that the token and the configuration share. oidcc then verifies
  # that the signed `aud` contains it.
  defp pick_audience(claims, audiences) do
    case audience_overlap(claims["aud"], audiences) do
      [client_id | _] -> {:ok, client_id}
      [] -> {:error, :invalid_audience}
    end
  end

  defp client_context(client_id) do
    case Oidcc.ClientContext.from_configuration_worker(@provider, client_id, :unauthenticated) do
      {:ok, context} -> {:ok, context}
      {:error, _} -> {:error, :auth_unavailable}
    end
  catch
    :exit, _ -> {:error, :auth_unavailable}
  end

  defp validate_jwt(token, context, algorithms) do
    opts = %{
      signing_algs: algorithms,
      refresh_jwks: fn jwks, kid -> refresh_jwks(jwks, kid) end
    }

    case Oidcc.Token.validate_jwt(token, context, opts) do
      {:ok, claims} -> {:ok, claims}
      {:error, :no_jwks} -> {:error, :auth_unavailable}
      {:error, :token_expired} -> {:error, :invalid_expiration}
      {:error, :token_not_yet_valid} -> {:error, :not_yet_valid}
      {:error, {:missing_claim, {"iss", _}, _}} -> {:error, :invalid_issuer}
      {:error, {:missing_claim, {"aud", _}, _}} -> {:error, :invalid_audience}
      {:error, _} -> {:error, :invalid_token}
    end
  end

  # Called by oidcc for a kid the held key set lacks. Fetches the key set
  # itself, at most once per @refetch_ms, so that a failed fetch (503) can be
  # told from a fetch that succeeded without the kid (the token is rejected,
  # 401). Inside the window, the outcome of the last fetch stands. A fetched key
  # set is also handed to the provider worker, which then holds it.
  defp refresh_jwks(old_jwks, _kid) do
    now = System.os_time(:millisecond)
    last = :atomics.get(throttle(), 1)

    if last != 0 and now >= last and now - last < @refetch_ms do
      if :atomics.get(throttle(), 2) == 1, do: {:error, :no_jwks}, else: {:ok, old_jwks}
    else
      :atomics.put(throttle(), 1, now)
      fetch_jwks(old_jwks)
    end
  end

  defp fetch_jwks(old_jwks) do
    oidc = config()[:oidc] || []
    opts = Keyword.get(oidc, :provider_opts, %{})

    with %{jwks_uri: uri} when is_binary(uri) <-
           Oidcc.ProviderConfiguration.Worker.get_provider_configuration(@provider),
         # The Erlang module returns jose records, which is what oidcc's validation expects.
         {:ok, {jwks, _expiry}} <- :oidcc_provider_configuration.load_jwks(uri, opts) do
      :atomics.put(throttle(), 2, 0)
      :oidcc_provider_configuration_worker.refresh_jwks(@provider)
      {:ok, jwks}
    else
      _ -> failed_fetch(old_jwks)
    end
  rescue
    _ -> failed_fetch(old_jwks)
  catch
    :exit, _ -> failed_fetch(old_jwks)
  end

  defp failed_fetch(_old_jwks) do
    :atomics.put(throttle(), 2, 1)
    {:error, :no_jwks}
  end

  defp throttle do
    case :persistent_term.get(@throttle_key, nil) do
      nil ->
        ref = :atomics.new(2, signed: true)
        :persistent_term.put(@throttle_key, ref)
        ref

      ref ->
        ref
    end
  end

  # claims checks shared by both modes

  defp check_common(claims) do
    now = Joken.current_time()

    cond do
      not valid_subject?(claims["sub"]) -> {:error, :invalid_subject}
      not is_number(claims["exp"]) -> {:error, :invalid_expiration}
      claims["exp"] + @leeway <= now -> {:error, :invalid_expiration}
      not valid_time?(claims["nbf"], &(&1 - @leeway <= now)) -> {:error, :not_yet_valid}
      not valid_time?(claims["iat"], &(&1 - @leeway <= now)) -> {:error, :invalid_issued_at}
      true -> :ok
    end
  end

  # A NUL is refused too: PostgreSQL cannot store it in the `users.subject` column.
  defp valid_subject?(sub),
    do:
      is_binary(sub) and byte_size(sub) in 1..@max_subject_bytes and
        NaradaWeb.Params.nul_free?(sub)

  defp valid_time?(nil, _fun), do: true
  defp valid_time?(value, fun) when is_number(value), do: fun.(value)
  defp valid_time?(_, _), do: false

  defp audiences(config) do
    config
    |> Keyword.get(:audiences, [])
    |> List.wrap()
    |> Enum.filter(&(is_binary(&1) and &1 != ""))
  end

  defp config, do: Application.get_env(:narada, Narada.Auth, [])
end
