defmodule Narada.AuthOidcTest do
  # Not async: starts the named oidcc provider worker and overrides the global config.
  use ExUnit.Case, async: false

  import Plug.Conn
  import Plug.Test, only: [conn: 2]

  alias Narada.Auth

  # oidcc refuses plain-http URLs unless told otherwise: tests only.
  @provider_opts %{quirks: %{allow_unsafe_http: true}}

  defmodule Stub do
    @moduledoc false
    # A local identity provider: discovery and a JWKS, with switches to make
    # either one fail.
    use Plug.Router

    plug :match
    plug :dispatch

    get "/.well-known/openid-configuration" do
      state = Agent.get(Narada.AuthOidcTest.State, & &1)

      if state.fail_discovery do
        send_resp(conn, 500, "down")
      else
        base = "http://#{conn.host}:#{conn.port}"

        json(conn, %{
          issuer: base,
          authorization_endpoint: base <> "/authorize",
          token_endpoint: base <> "/token",
          jwks_uri: base <> "/jwks",
          scopes_supported: ["openid"],
          response_types_supported: ["code"],
          subject_types_supported: ["public"],
          id_token_signing_alg_values_supported: ["RS256", "ES256"]
        })
      end
    end

    get "/jwks" do
      state =
        Agent.get_and_update(
          Narada.AuthOidcTest.State,
          &{&1, %{&1 | jwks_hits: &1.jwks_hits + 1}}
        )

      if state.fail_jwks do
        send_resp(conn, 500, "down")
      else
        json(conn, %{keys: state.keys})
      end
    end

    match _ do
      send_resp(conn, 404, "")
    end

    defp json(conn, body) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(200, Jason.encode!(body))
    end
  end

  setup do
    config = Application.fetch_env!(:narada, Narada.Auth)
    on_exit(fn -> Application.put_env(:narada, Narada.Auth, config) end)

    start_supervised!(%{
      id: :state,
      start:
        {Agent, :start_link,
         [
           fn -> %{keys: [], fail_jwks: false, fail_discovery: false, jwks_hits: 0} end,
           [name: __MODULE__.State]
         ]}
    })

    bandit = start_supervised!({Bandit, plug: Stub, port: 0, ip: :loopback})
    {:ok, {_ip, port}} = ThousandIsland.listener_info(bandit)
    issuer = "http://127.0.0.1:#{port}"

    Application.put_env(
      :narada,
      Narada.Auth,
      Keyword.merge(config,
        mode: :oidc,
        audiences: ["api", "web"],
        oidc: [issuer: issuer, algorithms: ["RS256", "ES256"], provider_opts: @provider_opts]
      )
    )

    Auth.reset_refetch_throttle()

    %{
      issuer: issuer,
      rsa: new_key({:rsa, 2048}, "rsa-1", "RS256"),
      ec: new_key({:ec, "P-256"}, "ec-1", "ES256")
    }
  end

  defp new_key(spec, kid, alg) do
    jwk = JOSE.JWK.generate_key(spec)
    {_, private} = JOSE.JWK.to_map(jwk)
    {_, public} = JOSE.JWK.to_public_map(jwk)
    public = Map.merge(public, %{"kid" => kid, "alg" => alg, "use" => "sig"})
    %{kid: kid, alg: alg, private: private, public: public, jwk: jwk}
  end

  defp set(changes), do: Agent.update(__MODULE__.State, &Map.merge(&1, Map.new(changes)))
  defp publish(keys), do: set(keys: Enum.map(keys, & &1.public))

  defp start_worker(issuer, opts \\ %{}) do
    spec =
      Auth.provider_child_spec(
        Application.fetch_env!(:narada, Narada.Auth)
        |> Keyword.put(:oidc, issuer: issuer, provider_opts: @provider_opts)
      )

    {mod, worker} = spec

    worker =
      worker
      |> Map.merge(%{
        backoff_min: 50,
        backoff_max: 200,
        provider_configuration_opts: @provider_opts
      })
      |> Map.merge(opts)

    start_supervised!({mod, worker})
    # Waits for the first load: the call is served after discovery and the JWKS fetch.
    # (the Erlang module: the Elixir wrapper cannot convert an undefined JWKS)
    :oidcc_provider_configuration_worker.get_jwks(Auth.provider_name())
  end

  defp token(key, issuer, extra \\ %{}, header \\ %{}) do
    claims =
      Map.merge(
        %{
          "sub" => "user-1",
          "iss" => issuer,
          "aud" => "api",
          "iat" => Joken.current_time(),
          "exp" => Joken.current_time() + 3_600
        },
        extra
      )

    signer = Joken.Signer.create(key.alg, key.private, Map.merge(%{"kid" => key.kid}, header))
    {:ok, token, _} = Joken.encode_and_sign(claims, signer)
    token
  end

  describe "with the provider loaded" do
    setup %{issuer: issuer, rsa: rsa, ec: ec} do
      publish([rsa, ec])
      start_worker(issuer)
      :ok
    end

    test "valid RS256", %{rsa: rsa, issuer: issuer} do
      assert {:ok, %{"sub" => "user-1"}} = rsa |> token(issuer) |> Auth.verify_token()
    end

    test "valid ES256", %{ec: ec, issuer: issuer} do
      assert {:ok, %{"sub" => "user-1"}} = ec |> token(issuer) |> Auth.verify_token()
    end

    test "wrong iss", %{rsa: rsa, issuer: issuer} do
      assert {:error, :invalid_issuer} =
               rsa |> token(issuer, %{"iss" => "https://evil.example"}) |> Auth.verify_token()
    end

    test "wrong aud", %{rsa: rsa, issuer: issuer} do
      assert {:error, :invalid_audience} =
               rsa |> token(issuer, %{"aud" => "someone-else"}) |> Auth.verify_token()

      assert {:error, :invalid_audience} =
               rsa |> token(issuer, %{"aud" => ["someone-else"]}) |> Auth.verify_token()
    end

    test "an aud list that overlaps is accepted", %{rsa: rsa, issuer: issuer} do
      assert {:ok, _} = rsa |> token(issuer, %{"aud" => ["other", "web"]}) |> Auth.verify_token()
    end

    test "expired, with the 30 second leeway", %{rsa: rsa, issuer: issuer} do
      assert {:error, :invalid_expiration} =
               rsa |> token(issuer, %{"exp" => Joken.current_time() - 120}) |> Auth.verify_token()

      assert {:ok, _} =
               rsa |> token(issuer, %{"exp" => Joken.current_time() - 10}) |> Auth.verify_token()
    end

    test "iat more than 30 seconds ahead", %{rsa: rsa, issuer: issuer} do
      assert {:error, :invalid_issued_at} =
               rsa |> token(issuer, %{"iat" => Joken.current_time() + 300}) |> Auth.verify_token()
    end

    test "sub is required", %{rsa: rsa, issuer: issuer} do
      assert {:error, _} = rsa |> token(issuer, %{"sub" => ""}) |> Auth.verify_token()
    end

    test "alg confusion: HS256 signed with the RSA public key bytes", %{rsa: rsa, issuer: issuer} do
      {_, pem} = rsa.jwk |> JOSE.JWK.to_public() |> JOSE.JWK.to_pem()
      hs = %{kid: rsa.kid, alg: "HS256", private: pem}
      assert {:error, :invalid_algorithm} = hs |> token(issuer) |> Auth.verify_token()
    end

    test "alg none", %{rsa: rsa, issuer: issuer} do
      header = Base.url_encode64(~s({"alg":"none","kid":"#{rsa.kid}"}), padding: false)

      payload =
        Jason.encode!(%{
          "sub" => "user-1",
          "iss" => issuer,
          "aud" => "api",
          "iat" => Joken.current_time(),
          "exp" => Joken.current_time() + 3_600
        })
        |> Base.url_encode64(padding: false)

      assert {:error, :invalid_algorithm} = Auth.verify_token("#{header}.#{payload}.")
    end

    test "a forged signature is rejected", %{rsa: rsa, issuer: issuer} do
      other = new_key({:rsa, 2048}, rsa.kid, "RS256")
      assert {:error, _} = other |> token(issuer) |> Auth.verify_token()
    end

    test "an unknown kid triggers a refetch and a rotated key is accepted", %{
      issuer: issuer,
      rsa: rsa
    } do
      rotated = new_key({:rsa, 2048}, "rsa-2", "RS256")
      publish([rsa, rotated])
      assert {:ok, _} = rotated |> token(issuer) |> Auth.verify_token()
    end

    test "an unknown kid with the refetch failing gives auth_unavailable", %{issuer: issuer} do
      rotated = new_key({:rsa, 2048}, "rsa-3", "RS256")
      set(fail_jwks: true)
      assert {:error, :auth_unavailable} = rotated |> token(issuer) |> Auth.verify_token()
    end

    test "an unknown kid that is still missing after a successful refetch is a 401", %{
      issuer: issuer
    } do
      stranger = new_key({:rsa, 2048}, "nobody-publishes-this", "RS256")
      assert {:error, :invalid_token} = stranger |> token(issuer) |> Auth.verify_token()
    end

    test "refetches for unknown kids are throttled, and a failure stands inside the window", %{
      issuer: issuer
    } do
      hits = fn -> Agent.get(__MODULE__.State, & &1.jwks_hits) end
      before = hits.()

      for n <- 1..3 do
        stranger = new_key({:rsa, 2048}, "forged-#{n}", "RS256")
        assert {:error, :invalid_token} = stranger |> token(issuer) |> Auth.verify_token()
      end

      # one fetch of ours, plus the worker's own reload after it
      assert hits.() - before <= 2

      Auth.reset_refetch_throttle()
      set(fail_jwks: true)
      after_first = hits.()
      stranger = new_key({:rsa, 2048}, "forged-4", "RS256")
      assert {:error, :auth_unavailable} = stranger |> token(issuer) |> Auth.verify_token()
      during = hits.()
      assert {:error, :auth_unavailable} = stranger |> token(issuer) |> Auth.verify_token()
      assert hits.() == during
      assert during > after_first
    end

    test "the plug answers 503 auth_unavailable in that case", %{issuer: issuer} do
      rotated = new_key({:rsa, 2048}, "rsa-4", "RS256")
      set(fail_jwks: true)

      conn =
        conn(:get, "/")
        |> put_req_header("authorization", "Bearer " <> token(rotated, issuer))
        |> NaradaWeb.AuthPlug.call([])

      assert conn.status == 503

      assert %{"error" => %{"code" => 503, "message" => "auth_unavailable"}} =
               Jason.decode!(conn.resp_body)
    end
  end

  describe "without keys" do
    test "no provider worker running gives auth_unavailable", %{rsa: rsa, issuer: issuer} do
      assert {:error, :auth_unavailable} = rsa |> token(issuer) |> Auth.verify_token()
    end

    test "a provider whose discovery fails gives auth_unavailable", %{rsa: rsa, issuer: issuer} do
      set(fail_discovery: true)
      start_worker(issuer)
      assert {:error, :auth_unavailable} = rsa |> token(issuer) |> Auth.verify_token()
    end

    test "boot does not fail and the worker recovers once the provider is up", %{
      rsa: rsa,
      issuer: issuer
    } do
      set(fail_discovery: true)
      publish([rsa])
      start_worker(issuer)
      assert {:error, :auth_unavailable} = rsa |> token(issuer) |> Auth.verify_token()

      set(fail_discovery: false)
      assert eventually(fn -> match?({:ok, _}, rsa |> token(issuer) |> Auth.verify_token()) end)
    end
  end

  test "children starts the provider worker only in oidc mode" do
    assert [{Oidcc.ProviderConfiguration.Worker, %{name: Narada.Auth.OIDC}}] = Auth.children()

    config = Application.fetch_env!(:narada, Narada.Auth)
    Application.put_env(:narada, Narada.Auth, Keyword.put(config, :mode, :hs256))
    assert [] = Auth.children()
  end

  defp eventually(fun, tries \\ 40) do
    cond do
      fun.() ->
        true

      tries == 0 ->
        false

      true ->
        Process.sleep(50)
        eventually(fun, tries - 1)
    end
  end
end
