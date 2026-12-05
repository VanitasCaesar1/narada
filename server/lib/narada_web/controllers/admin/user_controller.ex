defmodule NaradaWeb.Admin.UserController do
  use NaradaWeb, :controller

  alias Narada.Accounts

  action_fallback NaradaWeb.FallbackController

  def suspend(conn, %{"subject" => subject}) do
    with {:ok, user} <- Accounts.ensure_user(subject),
         {:ok, user} <- Accounts.suspend(user.id) do
      render_status(conn, user)
    end
  end

  def unsuspend(conn, %{"subject" => subject}) do
    with {:ok, user} <- Accounts.find_by_subject(subject),
         {:ok, user} <- Accounts.unsuspend(user.id) do
      render_status(conn, user)
    end
  end

  defp render_status(conn, user) do
    json(conn, %{data: %{user_id: user.id, subject: user.subject, status: user.status}})
  end
end
