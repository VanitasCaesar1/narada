defmodule NaradaWeb.FallbackController do
  @moduledoc """
  Turns `{:error, reason}` from a controller action into the error object. Every reason goes
  through `NaradaWeb.ErrorCodes.from_reason/1`; the admin API (`/admin/v1`) uses
  `from_reason/2` with `:admin`, which also maps the admin-only reasons. A reason that is not in
  the table is `internal` and is logged by `from_reason/1`.
  """
  use NaradaWeb, :controller

  alias NaradaWeb.ErrorCodes
  alias NaradaWeb.ErrorJSON

  def call(conn, {:error, reason}) do
    {code, details} = from_reason(conn, reason)
    ErrorJSON.respond(conn, code, details)
  end

  def call(conn, other), do: call(conn, {:error, other})

  defp from_reason(%Plug.Conn{path_info: ["admin" | _]}, reason),
    do: ErrorCodes.from_reason(reason, :admin)

  defp from_reason(_conn, reason), do: ErrorCodes.from_reason(reason)
end
