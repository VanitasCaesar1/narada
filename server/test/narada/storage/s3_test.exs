defmodule Narada.Storage.S3Test do
  use ExUnit.Case, async: true

  alias Narada.Storage.S3

  @key "attachments/room-1/0d0e8a3c-5a52-4cf8-9a0c-1e2f6f3a9d11"
  @md5 Base.encode64(:crypto.hash(:md5, "body"))
  @meta %{content_type: "image/png", size_bytes: 4, md5_b64: @md5}

  defp query(url), do: url |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

  describe "presign_put/3" do
    test "uses the public host, path style, and signs exactly the four headers" do
      assert {:ok, %{url: url, headers: headers, expires_at: expires_at}} =
               S3.presign_put(@key, @meta, 900)

      uri = URI.parse(url)
      assert uri.scheme == "https"
      assert uri.host == "files.narada.test"
      assert uri.path == "/narada-test/" <> @key

      query = query(url)
      assert query["X-Amz-Algorithm"] == "AWS4-HMAC-SHA256"
      assert query["X-Amz-SignedHeaders"] == "content-length;content-md5;content-type;host"
      assert query["X-Amz-Credential"] =~ "test-access-key/"
      assert query["X-Amz-Credential"] =~ "/test-region-1/s3/aws4_request"
      assert is_binary(query["X-Amz-Signature"])

      assert headers == %{
               "content-type" => "image/png",
               "content-length" => "4",
               "content-md5" => @md5
             }

      assert query["X-Amz-Expires"] == "900"
      assert_in_delta DateTime.diff(expires_at, DateTime.utc_now()), 900, 5
    end

    test "a changed signed header changes the signature" do
      {:ok, %{url: a}} = S3.presign_put(@key, @meta, 900)

      {:ok, %{url: b}} =
        S3.presign_put(@key, %{@meta | md5_b64: Base.encode64(:crypto.hash(:md5, "x"))}, 900)

      refute query(a)["X-Amz-Signature"] == query(b)["X-Amz-Signature"]
    end

    test "virtual-hosted style puts the bucket in the host" do
      put_s3(force_path_style: false)

      {:ok, %{url: url}} = S3.presign_put(@key, @meta, 900)
      uri = URI.parse(url)
      assert uri.host == "narada-test.files.narada.test"
      assert uri.path == "/" <> @key
    end
  end

  describe "presign_get/3" do
    test "pins the response content type and disposition" do
      assert {:ok, %{url: url, expires_at: %DateTime{}}} =
               S3.presign_get(@key, %{filename: "pic.png", content_type: "image/png"}, 300)

      query = query(url)
      assert query["X-Amz-SignedHeaders"] == "host"
      assert query["X-Amz-Expires"] == "300"
      assert query["response-content-type"] == "image/png"
      assert query["response-content-disposition"] =~ "inline; filename=\"pic.png\""
    end
  end

  describe "head/1" do
    test "signs the request to the internal host and reads size and type" do
      stub(fn conn ->
        assert conn.method == "HEAD"
        assert conn.host == "minio.internal"
        assert conn.request_path == "/narada-test/" <> @key
        assert [auth] = Plug.Conn.get_req_header(conn, "authorization")
        assert auth =~ "AWS4-HMAC-SHA256"

        conn
        |> Plug.Conn.put_resp_header("content-type", "image/png")
        |> Plug.Conn.put_resp_header("content-length", "42")
        |> Plug.Conn.send_resp(200, "")
      end)

      assert {:ok, %{size: 42, content_type: "image/png"}} = S3.head(@key)
    end

    test "404 is not_found, 503 and a timeout are errors" do
      stub(&Plug.Conn.send_resp(&1, 404, ""))
      assert {:error, :object_missing} = S3.head(@key)

      stub(&Plug.Conn.send_resp(&1, 503, ""))
      assert {:error, {:http_status, 503}} = S3.head(@key)

      stub(&Req.Test.transport_error(&1, :timeout))
      assert {:error, %{reason: :timeout}} = S3.head(@key)
    end
  end

  describe "delete/1" do
    test "signs the request to the internal host" do
      stub(fn conn ->
        assert conn.method == "DELETE"
        assert conn.host == "minio.internal"
        assert [auth] = Plug.Conn.get_req_header(conn, "authorization")
        assert auth =~ "AWS4-HMAC-SHA256"
        Plug.Conn.send_resp(conn, 204, "")
      end)

      assert :ok = S3.delete(@key)
    end

    test "a 404 returns :ok, a 500 and a timeout are errors" do
      stub(&Plug.Conn.send_resp(&1, 404, ""))
      assert :ok = S3.delete(@key)

      stub(&Plug.Conn.send_resp(&1, 500, ""))
      assert {:error, {:http_status, 500}} = S3.delete(@key)

      stub(&Req.Test.transport_error(&1, :timeout))
      assert {:error, %{reason: :timeout}} = S3.delete(@key)
    end
  end

  test "request options carry verified TLS for https, timeouts, no retry and the test plug" do
    options = S3.request_options("https://s3.example.com")

    assert options[:connect_options][:timeout] == 5_000
    assert options[:connect_options][:transport_opts][:verify] == :verify_peer
    assert [_ | _] = options[:connect_options][:transport_opts][:cacerts]
    assert options[:receive_timeout] == 10_000
    assert options[:retry] == false
    assert options[:plug] == {Req.Test, Narada.Storage.S3}
  end

  test "request options leave TLS options off for an http endpoint" do
    options = S3.request_options("http://minio:9000")

    assert options[:connect_options] == [timeout: 5_000]
    assert options[:receive_timeout] == 10_000
    assert options[:retry] == false
  end

  defp stub(fun), do: Req.Test.stub(Narada.Storage.S3, fun)

  # Overrides S3 settings for this test only. Async-unsafe in general, so only
  # the virtual-hosted test uses it, restoring the value afterwards.
  defp put_s3(overrides) do
    previous = Application.get_env(:narada, S3)
    Application.put_env(:narada, S3, Keyword.merge(previous, overrides))
    on_exit(fn -> Application.put_env(:narada, S3, previous) end)
  end
end
