defmodule NaradaWeb.CORS do
  @moduledoc false
  # Clients authenticate with bearer tokens, never cookies, so credentials are
  # not allowed. Admin routes get no CORS at all. A preflight is answered only
  # for an allowed origin; any other preflight is refused with 403.
  @behaviour Plug

  import Plug.Conn

  @max_age "600"

  def init(opts), do: opts

  def call(%Plug.Conn{path_info: ["admin" | _]} = conn, _opts), do: conn

  def call(conn, _opts) do
    origins = Application.get_env(:narada, :allowed_origins, [])
    origin = get_req_header(conn, "origin") |> List.first()
    allowed? = origin != nil and (origins == ["*"] or origin in origins)
    preflight? = conn.method == "OPTIONS" and origin != nil

    cond do
      allowed? and preflight? ->
        conn |> put_cors_headers(origin) |> send_resp(204, "") |> halt()

      allowed? ->
        put_cors_headers(conn, origin)

      preflight? ->
        conn |> put_resp_header("vary", "origin") |> send_resp(403, "") |> halt()

      true ->
        conn
    end
  end

  defp put_cors_headers(conn, origin) do
    conn
    |> put_resp_header("access-control-allow-origin", origin)
    |> put_resp_header("access-control-allow-headers", "authorization,content-type")
    |> put_resp_header("access-control-allow-methods", "GET,POST,PUT,PATCH,DELETE,OPTIONS")
    |> put_resp_header("access-control-max-age", @max_age)
    |> put_resp_header("access-control-expose-headers", "retry-after, x-request-id")
    |> put_resp_header("vary", "origin")
  end
end
