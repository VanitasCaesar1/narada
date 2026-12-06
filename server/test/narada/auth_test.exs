defmodule Narada.AuthTest do
  # Not async: the cases override the global Narada.Auth config.
  use ExUnit.Case, async: false

  alias Narada.Auth
  alias Narada.TestToken

  @secret "test-hs256-secret-with-at-least-32-bytes"

  setup do
    config = Application.fetch_env!(:narada, Narada.Auth)
    on_exit(fn -> Application.put_env(:narada, Narada.Auth, config) end)
    %{config: config}
  end

  defp now, do: Joken.current_time()

  defp sign(claims, secret \\ @secret, alg \\ "HS256") do
    {:ok, token, _} = Joken.encode_and_sign(claims, Joken.Signer.create(alg, secret))
    token
  end

  defp base(extra \\ %{}) do
    Map.merge(
      %{
        "sub" => "user-1",
        "iss" => "narada-test",
        "aud" => ["narada-test"],
        "exp" => now() + 3_600
      },
      extra
    )
  end

  defp put_hs256(config, hs256, audiences \\ nil) do
    config =
      config
      |> Keyword.put(:hs256, Keyword.merge(config[:hs256], hs256))
      |> then(&if(audiences, do: Keyword.put(&1, :audiences, audiences), else: &1))

    Application.put_env(:narada, Narada.Auth, config)
  end

  describe "hs256" do
    test "a valid token returns claims" do
      token = TestToken.sign("user-1")
      assert {:ok, claims} = Auth.verify_token(token)
      assert claims["sub"] == "user-1"
    end

    test "garbage and non-binary tokens are rejected" do
      assert {:error, _} = Auth.verify_token("not.a.jwt")
      assert {:error, _} = Auth.verify_token("")
      assert {:error, :missing_token} = Auth.verify_token(nil)
    end

    test "wrong secret" do
      assert {:error, _} =
               base() |> sign("another-secret-of-at-least-32-bytes!!") |> Auth.verify_token()
    end

    test "missing or invalid exp" do
      assert {:error, :invalid_expiration} =
               base() |> Map.delete("exp") |> sign() |> Auth.verify_token()

      assert {:error, :invalid_expiration} =
               base(%{"exp" => "soon"}) |> sign() |> Auth.verify_token()
    end

    test "exp leeway is 30 seconds" do
      assert {:ok, _} = base(%{"exp" => now() - 10}) |> sign() |> Auth.verify_token()

      assert {:error, :invalid_expiration} =
               base(%{"exp" => now() - 60}) |> sign() |> Auth.verify_token()
    end

    test "sub is required, non-empty, at most 255 bytes and free of NUL" do
      assert {:error, :invalid_subject} =
               base() |> Map.delete("sub") |> sign() |> Auth.verify_token()

      assert {:error, :invalid_subject} = base(%{"sub" => ""}) |> sign() |> Auth.verify_token()
      assert {:error, :invalid_subject} = base(%{"sub" => 42}) |> sign() |> Auth.verify_token()

      assert {:error, :invalid_subject} =
               base(%{"sub" => "a\u0000b"}) |> sign() |> Auth.verify_token()

      assert {:ok, _} =
               base(%{"sub" => String.duplicate("a", 255)}) |> sign() |> Auth.verify_token()

      assert {:error, :invalid_subject} =
               base(%{"sub" => String.duplicate("a", 256)}) |> sign() |> Auth.verify_token()
    end

    test "alg none and HS512 are rejected" do
      header = Base.url_encode64(~s({"alg":"none","typ":"JWT"}), padding: false)
      payload = base() |> Jason.encode!() |> Base.url_encode64(padding: false)
      assert {:error, _} = Auth.verify_token("#{header}.#{payload}.")
      assert {:error, _} = base() |> sign(@secret, "HS512") |> Auth.verify_token()
    end

    test "nbf in the future is rejected, within leeway accepted" do
      assert {:error, :not_yet_valid} =
               base(%{"nbf" => now() + 300}) |> sign() |> Auth.verify_token()

      assert {:ok, _} = base(%{"nbf" => now() + 10}) |> sign() |> Auth.verify_token()
    end

    test "iat more than 30 seconds ahead is rejected" do
      assert {:error, :invalid_issued_at} =
               base(%{"iat" => now() + 300}) |> sign() |> Auth.verify_token()

      assert {:ok, _} = base(%{"iat" => now() + 10}) |> sign() |> Auth.verify_token()
      assert {:ok, _} = base(%{"iat" => now() - 10}) |> sign() |> Auth.verify_token()
    end

    test "iss must match when issuer is set" do
      assert {:error, :invalid_issuer} =
               base(%{"iss" => "https://evil.example"}) |> sign() |> Auth.verify_token()

      assert {:error, :invalid_issuer} =
               base() |> Map.delete("iss") |> sign() |> Auth.verify_token()
    end

    test "iss is ignored when issuer is nil", %{config: config} do
      put_hs256(config, issuer: nil)
      assert {:ok, _} = base(%{"iss" => "anything"}) |> sign() |> Auth.verify_token()
      assert {:ok, _} = base() |> Map.delete("iss") |> sign() |> Auth.verify_token()
    end

    test "aud must overlap when audiences is set" do
      assert {:error, :invalid_audience} =
               base(%{"aud" => ["other-client"]}) |> sign() |> Auth.verify_token()

      assert {:error, :invalid_audience} =
               base() |> Map.delete("aud") |> sign() |> Auth.verify_token()

      assert {:ok, _} = base(%{"aud" => "narada-test"}) |> sign() |> Auth.verify_token()
      assert {:ok, _} = base(%{"aud" => ["x", "narada-test"]}) |> sign() |> Auth.verify_token()
    end

    test "aud is ignored when audiences is empty", %{config: config} do
      put_hs256(config, [], [])
      assert {:ok, _} = base(%{"aud" => ["other-client"]}) |> sign() |> Auth.verify_token()
      assert {:ok, _} = base() |> Map.delete("aud") |> sign() |> Auth.verify_token()
    end

    test "a missing mode is not configured", %{config: config} do
      Application.put_env(:narada, Narada.Auth, Keyword.delete(config, :mode))
      assert {:error, :auth_not_configured} = Auth.verify_token(TestToken.sign("user-1"))
    end
  end
end
