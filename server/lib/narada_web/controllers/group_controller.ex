defmodule NaradaWeb.GroupController do
  use NaradaWeb, :controller
  alias Narada.Chat

  def remove_member(conn, %{"id" => id, "user_id" => target_user_id}) do
    actor_id = conn.assigns.current_user_id

    case Chat.remove_member(id, actor_id, target_user_id) do
      {:ok, _} ->
        json(conn, %{ok: true})

      {:error, :not_found} ->
        conn |> put_status(404) |> json(%{error: %{code: 404, message: "not found"}})

      {:error, :forbidden} ->
        conn |> put_status(403) |> json(%{error: %{code: 403, message: "forbidden"}})

      {:error, :not_permitted} ->
        conn |> put_status(403) |> json(%{error: %{code: 403, message: "not_permitted"}})

      {:error, :not_group} ->
        conn |> put_status(422) |> json(%{error: %{code: 422, message: "not a group"}})

      {:error, :last_admin} ->
        conn
        |> put_status(422)
        |> json(%{error: %{code: 422, message: "cannot remove last admin"}})

      {:error, _} ->
        conn |> put_status(422) |> json(%{error: %{code: 422, message: "invalid"}})
    end
  end
end
