defmodule NaradaWeb.SyncController do
  use NaradaWeb, :controller

  def show(conn, params) do
    limit = parse_limit(params["limit"])

    case Narada.Sync.fetch(conn.assigns.current_user_id, params["cursor"], limit: limit) do
      {:ok, result} ->
        json(conn, result)

      {:error, {:cursor_expired, floor}} ->
        {:ok, snapshot} = Narada.Sync.full_snapshot(conn.assigns.current_user_id)

        conn
        |> put_status(:conflict)
        |> json(%{
          error: %{code: 409, message: "sync cursor expired"},
          requires_full_resync: true,
          floor_sequence: floor,
          resync: snapshot
        })

      {:error, :cursor_expired} ->
        {:ok, snapshot} = Narada.Sync.full_snapshot(conn.assigns.current_user_id)

        conn
        |> put_status(:conflict)
        |> json(%{
          error: %{code: 409, message: "sync cursor expired"},
          requires_full_resync: true,
          resync: snapshot
        })

      {:error, :invalid_cursor} ->
        conn
        |> put_status(:bad_request)
        |> json(%{error: %{code: 400, message: "invalid cursor"}})
    end
  end

  defp parse_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {limit, ""} when limit > 0 -> min(limit, 200)
      _ -> 100
    end
  end

  defp parse_limit(_value), do: 100
end
