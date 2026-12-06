defmodule NaradaWeb.SyncController do
  use NaradaWeb, :controller

  action_fallback NaradaWeb.FallbackController

  def show(conn, params) do
    limit = parse_limit(params["limit"])

    with {:ok, result} <-
           Narada.Sync.fetch(conn.assigns.current_user_id, params["cursor"], limit: limit) do
      json(conn, %{result | rooms: Enum.map(result.rooms, &NaradaWeb.RoomJSON.room/1)})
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
