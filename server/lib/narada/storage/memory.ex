defmodule Narada.Storage.Memory do
  @moduledoc """
  In-memory adapter for tests.

  State is a public named ETS table that `Narada.Application` starts in test. Keys
  contain the upload session id, so async tests do not collide.

  `head/1` and `delete/1` raise inside a database transaction, which turns "no
  storage network call inside a transaction" into a test assertion.
  """

  @behaviour Narada.Storage

  @table :narada_storage_memory

  @doc false
  def children do
    if Narada.Storage.adapter() == __MODULE__,
      do: [%{id: __MODULE__, start: {__MODULE__, :start_link, []}}],
      else: []
  end

  @doc false
  def start_link do
    Agent.start_link(
      fn -> :ets.new(@table, [:named_table, :public, :set, read_concurrency: true]) end,
      name: __MODULE__
    )
  end

  # Sobelow reads @sobelow_skip from the source; registering it stops the compiler warning that
  # the attribute is never read.
  Module.register_attribute(__MODULE__, :sobelow_skip, persist: true)

  @doc """
  Stores an object, as the client PUT to a presigned URL would. Rejects a body whose
  md5 differs from `content_md5_base64` (the signed `content-md5`).

  The content type is the one given in `opts`, else the one the presign recorded for
  the key, else `application/octet-stream`.
  """
  # md5 is the checksum the S3 protocol (content-md5) specifies; it is not used for security.
  @sobelow_skip ["Crypto.WeakHash"]
  def put(key, body, content_md5_base64, opts \\ []) do
    if Base.encode64(:crypto.hash(:md5, body)) == content_md5_base64 do
      content_type =
        opts[:content_type] || presigned_content_type(key) || "application/octet-stream"

      :ets.insert(@table, {{:object, key}, %{body: body, content_type: content_type}})
      :ok
    else
      {:error, :bad_digest}
    end
  end

  @doc "Makes the next `head(key)` return `fun.()` once."
  def stub_head(key, fun) when is_function(fun, 0) do
    :ets.insert(@table, {{:head_stub, key}, fun})
    :ok
  end

  @doc "Makes the next `delete(key)` return `fun.()` once."
  def stub_delete(key, fun) when is_function(fun, 0) do
    :ets.insert(@table, {{:delete_stub, key}, fun})
    :ok
  end

  @doc "The stored object `%{body, content_type}`, or nil."
  def object(key) do
    case :ets.lookup(@table, {:object, key}) do
      [{_, object}] -> object
      [] -> nil
    end
  end

  @impl true
  def presign_put(key, %{content_type: type, size_bytes: size, md5_b64: md5}, ttl_s) do
    :ets.insert(@table, {{:presigned, key}, %{content_type: type}})
    expires_at = expires_at(ttl_s)

    {:ok,
     %{
       url: "https://memory.storage.test/#{key}?expires=#{DateTime.to_unix(expires_at)}",
       headers: %{
         "content-type" => type,
         "content-length" => Integer.to_string(size),
         "content-md5" => md5
       },
       expires_at: expires_at
     }}
  end

  @impl true
  def presign_get(key, %{filename: filename, content_type: content_type}, ttl_s) do
    expires_at = expires_at(ttl_s)

    query =
      URI.encode_query(%{
        "response-content-type" => content_type,
        "response-content-disposition" =>
          Narada.Storage.content_disposition(filename, content_type),
        "expires" => DateTime.to_unix(expires_at)
      })

    {:ok, %{url: "https://memory.storage.test/#{key}?#{query}", expires_at: expires_at}}
  end

  @impl true
  def head(key) do
    refuse_in_transaction!(:head)

    case :ets.take(@table, {:head_stub, key}) do
      [{_, fun}] ->
        fun.()

      [] ->
        case object(key) do
          nil -> {:error, :object_missing}
          %{body: body, content_type: type} -> {:ok, %{size: byte_size(body), content_type: type}}
        end
    end
  end

  @impl true
  def delete(key) do
    refuse_in_transaction!(:delete)

    case :ets.take(@table, {:delete_stub, key}) do
      [{_, fun}] ->
        fun.()

      [] ->
        :ets.delete(@table, {:object, key})
        :ok
    end
  end

  defp presigned_content_type(key) do
    case :ets.lookup(@table, {:presigned, key}) do
      [{_, %{content_type: type}}] -> type
      [] -> nil
    end
  end

  defp refuse_in_transaction!(call) do
    if Narada.Repo.in_transaction?(),
      do: raise("Narada.Storage.#{call}/1 called inside a database transaction")
  end

  defp expires_at(ttl_s),
    do: DateTime.utc_now() |> DateTime.add(ttl_s, :second) |> DateTime.truncate(:second)
end
