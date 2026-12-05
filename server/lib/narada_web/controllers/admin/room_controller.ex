defmodule NaradaWeb.Admin.RoomController do
  use NaradaWeb, :controller

  alias Narada.Chat
  alias NaradaWeb.Admin.Payload

  action_fallback NaradaWeb.FallbackController

  def upsert(conn, %{"external_key" => external_key} = params) do
    with {:ok, room, status} <- Chat.upsert_room_by_key(external_key, params) do
      conn
      |> put_status(if status == :created, do: 201, else: 200)
      |> json(%{data: Payload.room_admin(room)})
    end
  end
end
