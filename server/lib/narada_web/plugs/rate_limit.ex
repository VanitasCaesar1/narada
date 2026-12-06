defmodule NaradaWeb.Plugs.RateLimit do
  @moduledoc """
  Applies `Narada.RateLimit` to every `/api/v1` route, keyed by the caller's `users.id`. The
  class comes from `NaradaWeb.RateLimitClasses`, so a controller never declares it. The plug
  runs in the `:api` pipeline after authentication.

  The router sets `conn.private.phoenix_controller` and `phoenix_action` only when it
  dispatches to the controller, after the pipeline has run. The plug therefore asks the router
  which controller and action the request matches (`Phoenix.Router.route_info/4`). That is one
  more route match per request.

  A limited request gets 429 `rate_limited`, with `Retry-After` and `details.retry_after` set to
  the seconds left in the current window (`Narada.RateLimit.retry_after/0`).
  """
  import Plug.Conn, only: [halt: 1]

  def init(opts), do: opts

  def call(%Plug.Conn{assigns: %{current_user_id: user_id}} = conn, _opts)
      when is_binary(user_id) do
    case class(conn) do
      nil -> conn
      class -> check(conn, user_id, class)
    end
  end

  def call(conn, _opts), do: conn

  defp check(conn, user_id, class) do
    case Narada.RateLimit.check(user_id, class) do
      :ok ->
        conn

      {:error, :rate_limited} ->
        {code, details} = NaradaWeb.ErrorCodes.from_reason(:rate_limited)
        conn |> NaradaWeb.ErrorJSON.respond(code, details) |> halt()
    end
  end

  defp class(%Plug.Conn{private: %{phoenix_controller: controller, phoenix_action: action}}),
    do: NaradaWeb.RateLimitClasses.for(controller, action)

  defp class(%Plug.Conn{private: %{phoenix_router: router}} = conn) do
    case Phoenix.Router.route_info(router, conn.method, conn.path_info, conn.host) do
      %{plug: controller, plug_opts: action} -> NaradaWeb.RateLimitClasses.for(controller, action)
      :error -> nil
    end
  end

  defp class(_conn), do: nil
end
