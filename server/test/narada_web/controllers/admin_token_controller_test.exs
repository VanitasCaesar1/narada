defmodule NaradaWeb.Admin.TokenControllerTest do
  use NaradaWeb.ConnCase, async: false

  setup %{conn: conn} do
    admin_env = Application.get_env(:narada, :admin)
    auth_env = Application.get_env(:narada, Narada.Auth)

    on_exit(fn ->
      Application.put_env(:narada, :admin, admin_env)
      Application.put_env(:narada, Narada.Auth, auth_env)
    end)

    {:ok, conn: put_req_header(conn, "authorization", "Bearer test-admin-key")}
  end

  defp enable_mint, do: put_admin(token_mint: true)

  defp put_admin(overrides) do
    env = Application.get_env(:narada, :admin)
    Application.put_env(:narada, :admin, Keyword.merge(env, overrides))
  end

  defp put_auth(overrides) do
    env = Application.get_env(:narada, Narada.Auth)
    Application.put_env(:narada, Narada.Auth, Keyword.merge(env, overrides))
  end

  defp claims(token) do
    {:ok, claims} = Joken.peek_claims(token)
    claims
  end

  test "the mint is off by default", %{conn: conn} do
    assert %{"error" => %{"code" => "token_mint_disabled"}} =
             conn |> post("/admin/v1/tokens", %{subject: "alice"}) |> json_response(403)
  end

  test "the mint is refused in oidc mode even with the flag", %{conn: conn} do
    enable_mint()
    put_auth(mode: :oidc)

    assert %{"error" => %{"code" => "token_mint_disabled"}} =
             conn |> post("/admin/v1/tokens", %{subject: "alice"}) |> json_response(403)
  end

  test "a minted token passes AuthPlug and carries the claims", %{conn: conn} do
    enable_mint()

    assert %{
             "data" => %{
               "token" => token,
               "token_type" => "Bearer",
               "expires_at" => expires_at,
               "user_id" => user_id,
               "subject" => "auth0|abc"
             }
           } =
             conn
             |> post("/admin/v1/tokens", %{subject: "auth0|abc", name: "Alice"})
             |> json_response(201)

    claims = claims(token)
    assert claims["sub"] == "auth0|abc"
    assert claims["nbf"] == claims["iat"]
    assert claims["exp"] == claims["iat"] + 3600
    assert is_binary(claims["jti"]) and claims["jti"] != ""
    assert claims["iss"] == "narada-test"
    assert claims["aud"] == "narada-test"
    assert claims["name"] == "Alice"
    assert {:ok, dt, 0} = DateTime.from_iso8601(expires_at)
    assert DateTime.to_unix(dt) == claims["exp"]
    assert_wire_timestamps(%{"expires_at" => expires_at})
    assert expires_at =~ ~r/\.\d{6}Z\z/

    inbox =
      build_conn()
      |> put_req_header("authorization", "Bearer #{token}")
      |> get("/api/v1/inbox")

    assert %{"data" => _} = json_response(inbox, 200)
    assert %Narada.Accounts.User{id: ^user_id} = Narada.Accounts.get_user(user_id)
  end

  test "iss and aud are left out when not configured", %{conn: conn} do
    enable_mint()

    put_auth(
      audiences: [],
      hs256: [secret: "test-hs256-secret-with-at-least-32-bytes", issuer: nil]
    )

    assert %{"data" => %{"token" => token}} =
             conn |> post("/admin/v1/tokens", %{subject: "alice"}) |> json_response(201)

    claims = claims(token)
    refute Map.has_key?(claims, "iss")
    refute Map.has_key?(claims, "aud")

    # Each token gets its own jti.
    assert %{"data" => %{"token" => other}} =
             conn |> post("/admin/v1/tokens", %{subject: "alice"}) |> json_response(201)

    assert claims(other)["jti"] != claims["jti"]
  end

  test "ttl_seconds sets the lifetime; outside 60 to 86400 gives 422", %{conn: conn} do
    enable_mint()

    assert %{"data" => %{"token" => token}} =
             conn
             |> post("/admin/v1/tokens", %{subject: "a", ttl_seconds: 60})
             |> json_response(201)

    assert claims(token)["exp"] - claims(token)["iat"] == 60

    for bad <- [59, 86_401, 0, -5, "soon", 60.5] do
      assert %{"error" => %{"code" => "validation_failed", "details" => %{"fields" => fields}}} =
               conn
               |> post("/admin/v1/tokens", %{subject: "a", ttl_seconds: bad})
               |> json_response(422)

      assert Map.has_key?(fields_by_name(fields), "ttl_seconds")
    end
  end

  test "a missing or oversized subject gives 422", %{conn: conn} do
    enable_mint()

    assert %{"error" => %{"code" => "validation_failed", "details" => %{"fields" => fields}}} =
             conn |> post("/admin/v1/tokens", %{}) |> json_response(422)

    assert Map.has_key?(fields_by_name(fields), "subject")

    assert %{"error" => %{"code" => "validation_failed"}} =
             conn
             |> post("/admin/v1/tokens", %{subject: String.duplicate("a", 256)})
             |> json_response(422)
  end
end
