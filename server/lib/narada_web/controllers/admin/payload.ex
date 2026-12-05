defmodule NaradaWeb.Admin.Payload do
  @moduledoc "The `member` and `room_admin` payloads of the admin API."

  alias Narada.Accounts

  @doc "`{user_id, subject, role, display_name, avatar_url, send_blocked}`."
  def member(member, user) do
    %{
      user_id: member.user_id,
      subject: user.subject,
      role: member.role,
      display_name: member.display_name,
      avatar_url: member.avatar_url,
      send_blocked: member.send_blocked
    }
  end

  @doc "A room with its active members. `room.members` must be preloaded."
  def room_admin(room) do
    users = room.members |> Enum.map(& &1.user_id) |> Accounts.users_by_ids()

    members =
      room.members
      |> Enum.map(&member(&1, Map.fetch!(users, &1.user_id)))
      |> Enum.sort_by(& &1.subject)

    %{
      id: room.id,
      external_key: room.external_key,
      kind: room.kind,
      name: room.name,
      frozen: room.frozen,
      send_until: room.send_until && DateTime.to_iso8601(room.send_until),
      inserted_at: DateTime.to_iso8601(room.inserted_at),
      members: members
    }
  end
end
