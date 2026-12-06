defmodule NaradaWeb.Plugs.RateLimit do
  @moduledoc """
  Applies `Narada.RateLimit` to the routes that declare it, keyed by the caller's `users.id`.
  Controllers declare the action per route, so a path never has to be matched by its suffix:

      plug NaradaWeb.Plugs.RateLimit, [action: :send] when action in [:send_message]

  A limited request gets 429 `rate_limited`, with `Retry-After` and `details.retry_after` set to
  the seconds left in the current window (`Narada.RateLimit.retry_after/0`).
  """
  import Plug.Conn, only: [halt: 1]

  def init(opts) do
    action = Keyword.fetch!(opts, :action)

    if action not in Narada.RateLimit.actions(),
      do: raise(ArgumentError, "unknown rate limit action #{inspect(action)}")

    action
  end

  def call(%Plug.Conn{assigns: %{current_user_id: user_id}} = conn, action)
      when is_binary(user_id) do
    case Narada.RateLimit.check(user_id, action) do
      :ok ->
        conn

      {:error, :rate_limited} ->
        {code, details} = NaradaWeb.ErrorCodes.from_reason(:rate_limited)
        conn |> NaradaWeb.ErrorJSON.respond(code, details) |> halt()
    end
  end

  def call(conn, _action), do: conn
end
