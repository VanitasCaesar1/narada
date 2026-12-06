defmodule Narada.ConfigTest do
  use ExUnit.Case, async: true

  alias Narada.Config

  describe "retention_days!/1" do
    test "unset gives nil" do
      assert Config.retention_days!(nil) == nil
      assert Config.retention_days!("") == nil
    end

    test "a positive integer gives that many days" do
      assert Config.retention_days!("30") == 30
      assert Config.retention_days!("1") == 1
    end

    test "zero, negative and non-numeric values raise" do
      for bad <- ["0", "-3", "abc", "1.5", "7d"] do
        assert_raise RuntimeError, ~r/NARADA_ATTACHMENT_RETENTION_DAYS/, fn ->
          Config.retention_days!(bad)
        end
      end
    end
  end

  describe "cluster_strategy!/1" do
    test "unset, empty and none give no topologies" do
      assert Config.cluster_strategy!(%{}) == []
      assert Config.cluster_strategy!(%{"NARADA_CLUSTER_STRATEGY" => ""}) == []
      assert Config.cluster_strategy!(%{"NARADA_CLUSTER_STRATEGY" => "none"}) == []
    end

    test "gossip" do
      assert Config.cluster_strategy!(%{"NARADA_CLUSTER_STRATEGY" => "gossip"}) ==
               [narada: [strategy: Cluster.Strategy.Gossip]]
    end

    test "dns reads the query" do
      env = %{"NARADA_CLUSTER_STRATEGY" => "dns", "NARADA_CLUSTER_DNS_QUERY" => "narada.internal"}

      assert [narada: [strategy: Cluster.Strategy.DNSPoll, config: config]] =
               Config.cluster_strategy!(env)

      assert config[:query] == "narada.internal"
      assert config[:node_basename] == "narada"
    end

    test "dns without a query raises" do
      assert_raise RuntimeError, ~r/NARADA_CLUSTER_DNS_QUERY/, fn ->
        Config.cluster_strategy!(%{"NARADA_CLUSTER_STRATEGY" => "dns"})
      end
    end

    test "an unknown strategy raises" do
      assert_raise RuntimeError, ~r/NARADA_CLUSTER_STRATEGY/, fn ->
        Config.cluster_strategy!(%{"NARADA_CLUSTER_STRATEGY" => "k8s"})
      end
    end
  end

  describe "admin_api_keys!/1" do
    @hash String.duplicate("ab", 32)

    test "unset or empty gives no keys" do
      assert Config.admin_api_keys!(nil) == []
      assert Config.admin_api_keys!("") == []
    end

    test "parses entries and lowercases the hex" do
      upper = String.upcase(@hash)

      assert Config.admin_api_keys!("ci:#{upper}, ops.1:#{@hash}") ==
               [{"ci", @hash}, {"ops.1", @hash}]
    end

    test "a malformed value raises" do
      for bad <- [
            "no-colon",
            "ci:short",
            ":#{@hash}",
            "ci:#{@hash}:extra",
            "ci:#{String.duplicate("zz", 32)}",
            "bad id:#{@hash}",
            "ci:#{@hash},",
            "ci:#{@hash},ci:#{@hash}"
          ] do
        assert_raise RuntimeError, ~r/NARADA_ADMIN_API_KEYS/, fn ->
          Config.admin_api_keys!(bad)
        end
      end
    end
  end

  describe "token_mint!/2" do
    test "unset, empty and false give false" do
      for value <- [nil, "", "false"], mode <- [:hs256, :oidc] do
        assert Config.token_mint!(value, mode) == false
      end
    end

    test "true works in hs256 mode" do
      assert Config.token_mint!("true", :hs256) == true
    end

    test "true in oidc mode raises" do
      assert_raise RuntimeError, ~r/NARADA_ADMIN_TOKEN_MINT/, fn ->
        Config.token_mint!("true", :oidc)
      end
    end

    test "other values raise" do
      assert_raise RuntimeError, ~r/NARADA_ADMIN_TOKEN_MINT/, fn ->
        Config.token_mint!("yes", :hs256)
      end
    end
  end

  describe "auth!/1" do
    @secret String.duplicate("s", 32)

    test "hs256" do
      env = %{
        "NARADA_AUTH_MODE" => "hs256",
        "NARADA_HS256_SECRET" => @secret,
        "NARADA_HS256_ISSUER" => "my-issuer",
        "NARADA_JWT_AUDIENCES" => "a, b,,"
      }

      assert Config.auth!(env) == [
               mode: :hs256,
               audiences: ["a", "b"],
               hs256: [secret: @secret, issuer: "my-issuer"]
             ]

      env = Map.drop(env, ["NARADA_HS256_ISSUER", "NARADA_JWT_AUDIENCES"])
      assert Config.auth!(env)[:audiences] == []
      assert Config.auth!(env)[:hs256][:issuer] == nil
    end

    test "oidc" do
      env = %{
        "NARADA_AUTH_MODE" => "oidc",
        "NARADA_OIDC_ISSUER" => "https://idp.example.com",
        "NARADA_JWT_AUDIENCES" => "api"
      }

      assert Config.auth!(env) == [
               mode: :oidc,
               audiences: ["api"],
               oidc: [issuer: "https://idp.example.com", algorithms: ["RS256", "ES256"]]
             ]

      assert Config.auth!(Map.put(env, "NARADA_OIDC_ALGORITHMS", "ES256"))[:oidc][:algorithms] ==
               ["ES256"]
    end

    test "a missing or unknown mode raises" do
      assert_raise RuntimeError, ~r/NARADA_AUTH_MODE is required/, fn -> Config.auth!(%{}) end

      assert_raise RuntimeError, ~r/NARADA_AUTH_MODE is required/, fn ->
        Config.auth!(%{"NARADA_AUTH_MODE" => ""})
      end

      assert_raise RuntimeError, ~r/NARADA_AUTH_MODE must be hs256 or oidc/, fn ->
        Config.auth!(%{"NARADA_AUTH_MODE" => "saml"})
      end
    end

    test "hs256 raises on a missing or short secret" do
      assert_raise RuntimeError, ~r/NARADA_HS256_SECRET is required/, fn ->
        Config.auth!(%{"NARADA_AUTH_MODE" => "hs256"})
      end

      assert_raise RuntimeError, ~r/at least 32 bytes/, fn ->
        Config.auth!(%{"NARADA_AUTH_MODE" => "hs256", "NARADA_HS256_SECRET" => "short"})
      end
    end

    test "oidc raises without an issuer or audiences" do
      assert_raise RuntimeError, ~r/NARADA_OIDC_ISSUER is required/, fn ->
        Config.auth!(%{"NARADA_AUTH_MODE" => "oidc", "NARADA_JWT_AUDIENCES" => "api"})
      end

      assert_raise RuntimeError, ~r/NARADA_JWT_AUDIENCES is required/, fn ->
        Config.auth!(%{"NARADA_AUTH_MODE" => "oidc", "NARADA_OIDC_ISSUER" => "https://idp"})
      end
    end

    test "oidc accepts only known asymmetric algorithms" do
      for alg <- ["HS256", "RS256,HS512", "none", "FOO", "RS265"] do
        assert_raise RuntimeError, ~r/asymmetric algorithms only/, fn ->
          Config.auth!(%{
            "NARADA_AUTH_MODE" => "oidc",
            "NARADA_OIDC_ISSUER" => "https://idp",
            "NARADA_JWT_AUDIENCES" => "api",
            "NARADA_OIDC_ALGORITHMS" => alg
          })
        end
      end
    end
  end

  describe "storage!/1" do
    @s3 %{
      "NARADA_S3_BUCKET" => "files",
      "NARADA_S3_ENDPOINT" => "http://minio:9000/",
      "NARADA_S3_REGION" => "eu-1",
      "NARADA_S3_ACCESS_KEY_ID" => "key",
      "NARADA_S3_SECRET_ACCESS_KEY" => "secret"
    }

    test "with the bucket unset it returns nil" do
      assert Config.storage!(%{}) == nil
      assert Config.storage!(%{"NARADA_S3_BUCKET" => ""}) == nil
      assert Config.storage!(Map.delete(@s3, "NARADA_S3_BUCKET")) == nil
    end

    test "with the bucket set it selects S3 with defaults" do
      assert [adapter: Narada.Storage.S3, prefix: "", s3: s3] = Config.storage!(@s3)

      assert s3[:bucket] == "files"
      assert s3[:endpoint] == "http://minio:9000"
      assert s3[:public_endpoint] == "http://minio:9000"
      assert s3[:region] == "eu-1"
      assert s3[:force_path_style] == false
    end

    test "reads the public endpoint, path style and prefix" do
      env =
        Map.merge(@s3, %{
          "NARADA_S3_PUBLIC_ENDPOINT" => "https://files.example.com",
          "NARADA_S3_FORCE_PATH_STYLE" => "true",
          "NARADA_STORAGE_PREFIX" => "prod/"
        })

      assert [adapter: _, prefix: "prod/", s3: s3] = Config.storage!(env)
      assert s3[:public_endpoint] == "https://files.example.com"
      assert s3[:force_path_style] == true
    end

    test "a missing endpoint, region or key raises" do
      for name <-
            ~w(NARADA_S3_ENDPOINT NARADA_S3_REGION NARADA_S3_ACCESS_KEY_ID NARADA_S3_SECRET_ACCESS_KEY) do
        assert_raise RuntimeError, ~r/#{name}/, fn -> Config.storage!(Map.delete(@s3, name)) end
        assert_raise RuntimeError, ~r/#{name}/, fn -> Config.storage!(Map.put(@s3, name, "")) end
      end
    end

    test "a bad endpoint or path-style value raises" do
      assert_raise RuntimeError, ~r/NARADA_S3_ENDPOINT must be/, fn ->
        Config.storage!(Map.put(@s3, "NARADA_S3_ENDPOINT", "minio:9000"))
      end

      assert_raise RuntimeError, ~r/NARADA_S3_FORCE_PATH_STYLE/, fn ->
        Config.storage!(Map.put(@s3, "NARADA_S3_FORCE_PATH_STYLE", "yes"))
      end
    end
  end

  describe "upload_max_bytes!/1" do
    test "unset or empty gives nil" do
      assert Config.upload_max_bytes!(nil) == nil
      assert Config.upload_max_bytes!("") == nil
    end

    test "an integer from 1 to 5 GiB" do
      assert Config.upload_max_bytes!("1") == 1
      assert Config.upload_max_bytes!(" 104857600 ") == 104_857_600
      assert Config.upload_max_bytes!("5368709120") == 5_368_709_120
    end

    test "anything else raises, naming the variable" do
      for bad <- ["0", "-1", "abc", "1.5", "5368709121", "25MB"] do
        assert_raise RuntimeError, ~r/NARADA_UPLOAD_MAX_BYTES/, fn ->
          Config.upload_max_bytes!(bad)
        end
      end
    end
  end

  describe "upload_allowed_types!/1" do
    test "unset or empty gives nil" do
      assert Config.upload_allowed_types!(nil) == nil
      assert Config.upload_allowed_types!("") == nil
      assert Config.upload_allowed_types!("  ") == nil
    end

    test "* alone allows any type" do
      assert Config.upload_allowed_types!("*") == ["*"]
      assert Config.upload_allowed_types!(" * ") == ["*"]
    end

    test "a list is trimmed, lower-cased and deduplicated" do
      assert Config.upload_allowed_types!("image/PNG, application/pdf ,image/png") ==
               ["image/png", "application/pdf"]
    end

    test "wildcards, parameters, bare words and a mixed * raise" do
      for bad <- [
            "image/*",
            "*/*",
            "text/plain; charset=utf-8",
            "png",
            "*,image/png",
            ",",
            "a/b/c"
          ] do
        assert_raise RuntimeError, ~r/NARADA_UPLOAD_ALLOWED_TYPES/, fn ->
          Config.upload_allowed_types!(bad)
        end
      end
    end
  end

  describe "rate_limit!/2" do
    test "unset or empty gives nil" do
      assert Config.rate_limit!(:send, nil) == nil
      assert Config.rate_limit!(:typing, "") == nil
    end

    test "an integer from 0 to 10000, where 0 is off" do
      assert Config.rate_limit!(:send, "0") == 0
      assert Config.rate_limit!(:reaction, "120") == 120
      assert Config.rate_limit!(:upload, "10000") == 10_000
    end

    test "every rate limit class parses" do
      assert Narada.Limits.rate_limit_actions() |> Enum.sort() ==
               ~w(presence reaction read receipt send socket_ticket sync typing upload write)a

      for action <- Narada.Limits.rate_limit_actions() do
        assert Config.rate_limit!(action, nil) == nil
        assert Config.rate_limit!(action, "") == nil
        assert Config.rate_limit!(action, "0") == 0
        assert Config.rate_limit!(action, " 77 ") == 77
        assert Config.rate_limit!(action, "10000") == 10_000
      end
    end

    test "anything else raises, naming the variable of that action" do
      for action <- Narada.Limits.rate_limit_actions(),
          name = "NARADA_RATE_LIMIT_" <> (action |> Atom.to_string() |> String.upcase()),
          bad <- ["-1", "10001", "abc", "1.5"] do
        assert_raise RuntimeError, ~r/#{name}/, fn -> Config.rate_limit!(action, bad) end
      end
    end
  end
end
