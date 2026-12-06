defmodule NaradaWeb.Admin.Payload do
  @moduledoc "The `room_admin` payload of the admin API."

  alias Narada.{Accounts, Timestamp}
  alias NaradaWeb.MemberJSON

  @doc "A room with its active members. `room.members` must be preloaded."
  def room_admin(room) do
    users = room.members |> Enum.map(& &1.user_id) |> Accounts.users_by_ids()

    members =
      room.members
      |> Enum.map(&MemberJSON.admin_member(&1, Map.fetch!(users, &1.user_id).subject))
      |> Enum.sort_by(& &1.subject)

    %{
      id: room.id,
      external_key: room.external_key,
      kind: room.kind,
      name: room.name,
      frozen: room.frozen,
      send_until: Timestamp.encode(room.send_until),
      created_at: Timestamp.encode(room.inserted_at),
      members: members
    }
  end
end
