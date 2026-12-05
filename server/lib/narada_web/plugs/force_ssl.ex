defmodule NaradaWeb.Plugs.ForceSSL do
  @moduledoc """
  Redirects plain HTTP requests to HTTPS and sets HSTS, at runtime.

  Whether it acts is decided per request from `:force_ssl` in the `:narada`
  application environment, which `config/runtime.exs` fills from
  `NARADA_FORCE_SSL` in production (default on; only the literal `false`
  turns it off). `GET /health` is never redirected, so probes that reach the
  container over plain HTTP keep working. The scheme is taken from
  `X-Forwarded-Proto` when a proxy sets it.

  An `enabled` option overrides the application environment (used by tests).
  """

  @behaviour Plug

  @health_path "/health"

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%Plug.Conn{request_path: @health_path} = conn, _opts), do: conn

  def call(conn, opts) do
    enabled =
      Keyword.get_lazy(opts, :enabled, fn -> Application.get_env(:narada, :force_ssl, false) end)

    if enabled do
      Plug.SSL.call(conn, Plug.SSL.init(rewrite_on: [:x_forwarded_proto]))
    else
      conn
    end
  end
end
