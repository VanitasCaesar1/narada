defmodule NaradaWeb.AuthPlug do
  @moduledoc """
  Bearer JWT plug for the JSON API. Resolves the token to a user (created on first
  sight) and assigns `current_user_id` as `users.id`. A token that is missing or not accepted
  gets 401 `unauthorized`, a suspended user 403 `account_suspended`, and a server that cannot
  verify tokens 503 `auth_unavailable`.
  """
  import Plug.Conn

  def init(opts), do: opts

  def call(conn, _opts) do
    with ["Bearer " <> token] <- get_req_header(conn, "authorization"),
         {:ok, claims} <- Narada.Auth.verify_token(token),
         {:ok, user} <- Narada.Accounts.resolve_claims(claims) do
      conn
      |> assign(:current_user, user)
      |> assign(:current_user_id, user.id)
    else
      {:error, reason} -> reject(conn, reason)
      _ -> reject(conn, :missing_token)
    end
  end

  # A rejection reason the table does not know is still a refused token, not a server fault.
  defp reject(conn, reason) do
    {code, details} =
      case NaradaWeb.ErrorCodes.from_reason(reason) do
        {:internal, _} -> {:unauthorized, %{}}
        mapped -> mapped
      end

    conn |> NaradaWeb.ErrorJSON.respond(code, details) |> halt()
  end
end
