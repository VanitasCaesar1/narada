defmodule Narada.Storage.S3 do
  @moduledoc """
  S3-compatible adapter, on Req.

  Presigned URLs come from `Req.Utils.aws_sigv4_url/1`. Its `:headers` option puts
  each header into the signed set, so a presigned PUT signs `content-length`,
  `content-md5`, `content-type` and `host`. HEAD and DELETE use Req's `:aws_sigv4`
  option against the internal endpoint.

  Every request carries verified TLS and explicit timeouts (see `request_options/0`).
  In test, `config :narada, Narada.Storage.S3, req_options: [plug: ...]` merges a
  stub plug into every request.
  """

  @behaviour Narada.Storage

  @impl true
  def presign_put(key, meta, ttl_s) do
    s3 = settings()
    now = now()

    headers = [
      {"content-type", meta.content_type},
      {"content-length", Integer.to_string(meta.size_bytes)},
      {"content-md5", meta.md5_b64}
    ]

    url = presigned_url(s3, :put, key, now, ttl_s, headers, [])

    {:ok,
     %{
       url: url,
       headers: Map.new(headers),
       expires_at: DateTime.add(now, ttl_s, :second)
     }}
  end

  @impl true
  def presign_get(key, %{filename: filename, content_type: content_type}, ttl_s) do
    s3 = settings()
    now = now()

    query = [
      {"response-content-type", content_type},
      {"response-content-disposition", Narada.Storage.content_disposition(filename, content_type)}
    ]

    {:ok,
     %{
       url: presigned_url(s3, :get, key, now, ttl_s, [], query),
       expires_at: DateTime.add(now, ttl_s, :second)
     }}
  end

  @impl true
  def head(key) do
    s3 = settings()

    case Req.head(request(s3, key)) do
      {:ok, %Req.Response{status: 200} = resp} ->
        {:ok, %{size: header_size(resp), content_type: header(resp, "content-type")}}

      {:ok, %Req.Response{status: 404}} ->
        {:error, :object_missing}

      {:ok, %Req.Response{status: status}} ->
        {:error, {:http_status, status}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def delete(key) do
    s3 = settings()

    case Req.delete(request(s3, key)) do
      {:ok, %Req.Response{status: status}} when status in [200, 202, 204, 404] -> :ok
      {:ok, %Req.Response{status: status}} -> {:error, {:http_status, status}}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc """
  The Req options set on every request: timeouts, no retry, and for an https
  endpoint verified TLS. TLS options are left off for http endpoints because
  Mint hands transport options to `:gen_tcp`, which rejects them. Test
  `:req_options` are merged on top.
  """
  def request_options(endpoint \\ nil) do
    endpoint = endpoint || config()[:endpoint]

    [
      connect_options: [timeout: 5_000] ++ tls_options(endpoint),
      receive_timeout: 10_000,
      retry: false
    ]
    |> Keyword.merge(Keyword.get(config(), :req_options, []))
  end

  defp tls_options(endpoint) do
    case endpoint && URI.parse(endpoint).scheme do
      "https" ->
        [transport_opts: [verify: :verify_peer, cacerts: :public_key.cacerts_get()]]

      _ ->
        []
    end
  end

  defp request(s3, key) do
    request_options(s3[:endpoint])
    |> Keyword.merge(
      url: object_url(s3, s3[:endpoint], key),
      aws_sigv4: [
        access_key_id: s3[:access_key_id],
        secret_access_key: s3[:secret_access_key],
        region: s3[:region],
        service: :s3
      ]
    )
    |> Req.new()
  end

  defp presigned_url(s3, method, key, now, ttl_s, headers, query) do
    [
      access_key_id: s3[:access_key_id],
      secret_access_key: s3[:secret_access_key],
      region: s3[:region],
      service: :s3,
      datetime: now,
      method: method,
      url: object_url(s3, s3[:public_endpoint] || s3[:endpoint], key),
      expires: ttl_s,
      headers: headers,
      query: query
    ]
    |> Req.Utils.aws_sigv4_url()
    |> URI.to_string()
  end

  # Path style: <endpoint>/<bucket>/<key>. Virtual-hosted: <bucket>.<host>/<key>.
  defp object_url(s3, endpoint, key) do
    uri = URI.parse(endpoint)

    {host, path} =
      if s3[:force_path_style],
        do: {uri.host, "/#{s3[:bucket]}/#{key}"},
        else: {"#{s3[:bucket]}.#{uri.host}", "/#{key}"}

    URI.to_string(%URI{scheme: uri.scheme, host: host, port: uri.port, path: path})
  end

  defp header_size(resp) do
    case header(resp, "content-length") do
      nil -> 0
      value -> String.to_integer(value)
    end
  end

  defp header(resp, name) do
    case Req.Response.get_header(resp, name) do
      [value | _] -> value
      [] -> nil
    end
  end

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:second)

  defp config, do: Application.get_env(:narada, __MODULE__, [])

  defp settings do
    config()
    |> Keyword.take([
      :endpoint,
      :public_endpoint,
      :region,
      :bucket,
      :access_key_id,
      :secret_access_key,
      :force_path_style
    ])
  end
end
