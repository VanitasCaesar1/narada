defmodule Narada.Storage do
  @moduledoc """
  Object storage behind attachments.

  The adapter is `config :narada, Narada.Storage, adapter: Narada.Storage.S3 |
  Narada.Storage.Memory | nil`. With no adapter every call returns
  `{:error, :storage_not_configured}`.

  Presigning is local computation. `head/1` and `delete/1` use the network, so
  callers must not run them inside a database transaction.
  """

  @type key :: String.t()

  @inline_types ~w(image/jpeg image/png image/webp image/gif image/heic image/heif)

  @callback presign_put(
              key,
              %{content_type: String.t(), size_bytes: non_neg_integer(), md5_b64: String.t()},
              pos_integer()
            ) ::
              {:ok,
               %{url: String.t(), headers: %{String.t() => String.t()}, expires_at: DateTime.t()}}
              | {:error, term}
  @callback presign_get(key, %{filename: String.t(), content_type: String.t()}, pos_integer()) ::
              {:ok, %{url: String.t(), expires_at: DateTime.t()}} | {:error, term}
  @callback head(key) ::
              {:ok, %{size: non_neg_integer(), content_type: String.t()}}
              | {:error, :object_missing | term}
  @callback delete(key) :: :ok | {:error, term}

  @doc "The configured adapter module, or nil."
  def adapter, do: :narada |> Application.get_env(__MODULE__, []) |> Keyword.get(:adapter)

  def configured?, do: adapter() != nil

  def presign_put(key, meta, ttl_s), do: call(:presign_put, [key, meta, ttl_s])
  def presign_get(key, meta, ttl_s), do: call(:presign_get, [key, meta, ttl_s])
  def head(key), do: call(:head, [key])
  def delete(key), do: call(:delete, [key])

  defp call(fun, args) do
    case adapter() do
      nil -> {:error, :storage_not_configured}
      module -> apply(module, fun, args)
    end
  end

  @doc """
  The `Content-Disposition` value for a download: `inline` for the raster image types in
  `@inline_types` and for video and audio types, otherwise `attachment` (so `image/svg+xml`
  and any other active content is never shown inline), with an ASCII fallback and an
  RFC 5987 `filename*`.
  """
  def content_disposition(filename, content_type) do
    fallback = String.replace(filename, ~r/[^\x20-\x7e]|["\\%;\/]/u, "_")

    "#{disposition_type(content_type)}; filename=\"#{fallback}\"; filename*=UTF-8''#{encode_5987(filename)}"
  end

  defp disposition_type(content_type) do
    if content_type in @inline_types or String.starts_with?(content_type, ["video/", "audio/"]),
      do: "inline",
      else: "attachment"
  end

  defp encode_5987(value), do: URI.encode(value, &attr_char?/1)

  defp attr_char?(c) when c in ?a..?z or c in ?A..?Z or c in ?0..?9, do: true
  defp attr_char?(c), do: c in ~c"!#$&+-.^_`|~"
end
