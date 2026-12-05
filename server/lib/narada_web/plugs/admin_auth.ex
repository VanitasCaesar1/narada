defmodule NaradaWeb.Plugs.AdminAuth do
  @moduledoc """
  Authorizes `/admin/v1` requests with an admin API key.

  The request sends `Authorization: Bearer <key>`. The plug hashes the key with
  SHA-256 and compares the hash with every configured hash through
  `Plug.Crypto.secure_compare/2`, with no early exit. The keys come from
  `config :narada, :admin, keys: [{id, sha256_hex}]` (`NARADA_ADMIN_API_KEYS`).

  A match assigns `:admin_key_id` and adds it to the Logger metadata. With no
  configured keys, every request gets 401, and a warning is logged once.
  Failures use the `/admin/v1` error envelope.
  """
  import Plug.Conn

  require Logger

  @warned_key {__MODULE__, :warned}

  def init(opts), do: opts

  def call(conn, _opts) do
    keys = configured_keys()
    if keys == [], do: warn_if_unconfigured()

    case key_id(conn, keys) do
      nil ->
        conn
        |> put_status(401)
        |> Phoenix.Controller.json(NaradaWeb.ErrorJSON.envelope(:unauthorized))
        |> halt()

      id ->
        Logger.metadata(admin_key_id: id)
        assign(conn, :admin_key_id, id)
    end
  end

  @doc "Logs the unconfigured warning, once per node. Boot calls it too."
  def warn_if_unconfigured do
    if configured_keys() == [] and :persistent_term.get(@warned_key, nil) == nil do
      :persistent_term.put(@warned_key, true)

      Logger.warning(
        "NARADA_ADMIN_API_KEYS is not set: the admin API answers 401 to every request"
      )
    end

    :ok
  end

  @doc false
  def reset_warning, do: :persistent_term.erase(@warned_key)

  defp configured_keys, do: :narada |> Application.get_env(:admin, []) |> Keyword.get(:keys, [])

  defp key_id(conn, keys) do
    with ["Bearer " <> key] <- get_req_header(conn, "authorization"),
         true <- key != "" do
      hash = Base.encode16(:crypto.hash(:sha256, key), case: :lower)

      Enum.reduce(keys, nil, fn {id, stored}, found ->
        if Plug.Crypto.secure_compare(stored, hash), do: id, else: found
      end)
    else
      _ -> nil
    end
  end
end
