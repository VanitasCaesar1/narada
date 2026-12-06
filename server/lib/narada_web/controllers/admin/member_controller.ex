defmodule NaradaWeb.Admin.MemberController do
  use NaradaWeb, :controller

  alias Narada.{Accounts, Chat}
  action_fallback NaradaWeb.FallbackController

  def put(conn, %{"room_id" => room_id, "subject" => subject} = params) do
    with {:ok, room} <- fetch_room(room_id),
         {:ok, input} <- Chat.normalize_member_params(room.kind, params),
         {:ok, user} <- member_user(room, subject),
         {:ok, member, status} <-
           Chat.put_member(room, input |> Map.delete(:subject) |> Map.put(:user_id, user.id)) do
      conn
      |> put_status(if status == :added, do: 201, else: 200)
      |> put_view(json: NaradaWeb.MemberJSON)
      |> render(:admin, member: member, subject: user.subject)
    end
  end

  def delete(conn, %{"room_id" => room_id, "subject" => subject} = params) do
    with {:ok, room} <- fetch_room(room_id),
         {:ok, reason} <- Chat.normalize_removal_reason(params["reason"]),
         {:ok, user} <- Accounts.find_by_subject(subject),
         {:ok, _result} <- Chat.remove_member_by_admin(room.id, user.id, reason) do
      send_resp(conn, :no_content, "")
    end
  end

  defp fetch_room(room_id) do
    with {:ok, id} <- Ecto.UUID.cast(room_id),
         %Chat.Room{} = room <- Chat.get_room(id) do
      {:ok, room}
    else
      _ -> {:error, :room_not_found}
    end
  end

  # A direct room's members are fixed, so a subject without a user row cannot be one of them.
  defp member_user(%{kind: "direct"}, subject) do
    case Accounts.find_by_subject(subject) do
      {:ok, user} -> {:ok, user}
      {:error, _} -> {:error, :direct_members_fixed}
    end
  end

  defp member_user(_room, subject), do: Accounts.ensure_user(subject)
end
