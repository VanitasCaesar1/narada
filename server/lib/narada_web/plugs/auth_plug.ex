defmodule NaradaWeb.AuthPlug do
  @moduledoc """
  Bearer JWT plug for the JSON API. Resolves the token to a user (created on first
  sight) and assigns `current_user_id` as `users.id`. A suspended user gets 403
  `account_suspended`.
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
      |> assign(:claims, claims)
    else
      {:error, :account_suspended} ->
        conn
        |> put_status(:forbidden)
        |> Phoenix.Controller.json(%{error: %{code: 403, message: "account_suspended"}})
        |> halt()

      {:error, :auth_unavailable} ->
        conn
        |> put_status(:service_unavailable)
        |> Phoenix.Controller.json(%{error: %{code: 503, message: "auth_unavailable"}})
        |> halt()

      _ ->
        conn
        |> put_status(:unauthorized)
        |> Phoenix.Controller.json(%{error: %{code: 401, message: "unauthorized"}})
        |> halt()
    end
  end
end
