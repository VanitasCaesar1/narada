defmodule NaradaWeb.RoomController do
  use NaradaWeb, :controller
  alias Narada.Chat
  alias Narada.Ledger

  action_fallback NaradaWeb.FallbackController

  plug NaradaWeb.Plugs.RateLimit, [action: :send] when action in [:send_message]
  plug NaradaWeb.Plugs.RateLimit, [action: :reaction] when action in [:set_reaction]

  def inbox(conn, _params) do
    rows = Chat.list_inbox(conn.assigns.current_user_id)
    json(conn, %{data: Enum.map(rows, &Chat.inbox_json/1)})
  end

  def archived(conn, _params) do
    rows = Chat.list_archived(conn.assigns.current_user_id)
    json(conn, %{data: Enum.map(rows, &Chat.inbox_json/1)})
  end

  def show(conn, %{"id" => id}) do
    user_id = conn.assigns.current_user_id

    with {:ok, room} <- fetch_room(id),
         %Chat.RoomMember{} = membership <-
           Chat.get_member(room.id, user_id) || {:error, :not_member} do
      json(conn, %{data: room_json(room, membership)})
    end
  end

  def send_message(conn, %{"id" => id} = params) do
    attrs =
      Map.take(params, ["body", "type", "custom", "silent", "reply_to_id", "client_message_id"])

    with {:ok, room} <- fetch_room(id),
         {:ok, msg} <- Chat.send_message(room.id, conn.assigns.current_user_id, attrs) do
      conn |> put_status(:created) |> json(%{data: message_json(msg)})
    end
  end

  def history(conn, %{"id" => id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, opts} <- history_options(params),
         {:ok, page} <- Ledger.history(room.id, conn.assigns.current_user_id, opts) do
      json(conn, %{
        data: Enum.map(page.data, &message_json/1),
        has_more: page.has_more,
        next_before_sequence: page.next_before_sequence,
        next_after_sequence: page.next_after_sequence,
        history_start_sequence: page.history_start_sequence
      })
    end
  end

  def replay(conn, %{"id" => id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, after_sequence} <- required_integer(params, "after_sequence", :invalid_cursor),
         {:ok, limit} <- optional_integer(params, "limit", :invalid_limit),
         {:ok, generation} <- optional_integer(params, "generation", :invalid_generation),
         {:ok, page} <-
           Ledger.replay(room.id, conn.assigns.current_user_id, after_sequence,
             limit: limit || 50,
             generation: generation
           ) do
      json(conn, page)
    end
  end

  def edit_message(conn, %{"id" => id, "message_id" => message_id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, expected_revision} <- required_revision(params),
         {:ok, operation_id} <- required_uuid(params, "operation_id"),
         {:ok, body} <- required_body(params),
         {:ok, message} <-
           Chat.edit_message(
             message_id,
             conn.assigns.current_user_id,
             room.id,
             body,
             expected_revision,
             operation_id
           ) do
      json(conn, %{data: message_json(message)})
    end
  end

  def delete_message(conn, %{"id" => id, "message_id" => message_id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, expected_revision} <- required_revision(params),
         {:ok, operation_id} <- required_uuid(params, "operation_id"),
         {:ok, message} <-
           Chat.delete_message(
             message_id,
             conn.assigns.current_user_id,
             room.id,
             expected_revision,
             operation_id
           ) do
      json(conn, %{data: message_json(message)})
    end
  end

  def set_reaction(conn, %{"id" => id, "message_id" => message_id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, operation_id} <- required_uuid(params, "operation_id"),
         {:ok, emoji} <- required_emoji(params),
         {:ok, present} <- required_boolean(params, "present"),
         {:ok, state} <-
           Chat.set_reaction(
             message_id,
             conn.assigns.current_user_id,
             emoji,
             present,
             room.id,
             operation_id
           ) do
      json(conn, %{data: %{state: state, present: present}})
    end
  end

  def read(conn, %{"id" => id} = params) do
    message_id = params["message_id"]

    with {:ok, room} <- fetch_room(id),
         {:ok, receipt} <- Chat.mark_read(message_id, conn.assigns.current_user_id, room.id) do
      membership = Chat.get_member(room.id, conn.assigns.current_user_id)

      json(conn, %{
        data: %{
          room_id: room.id,
          message_id: receipt.message_id,
          read: true,
          read_at: receipt.read_at,
          unread_count: membership.unread_count,
          last_read_sequence: membership.last_read_sequence,
          high_water_sequence: room.high_water_sequence
        }
      })
    end
  end

  def search_v1(conn, %{"id" => id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, limit} <- optional_integer(params, "limit", :invalid_limit),
         {:ok, page} <-
           Chat.search_messages_v1(room.id, conn.assigns.current_user_id,
             query: params["q"],
             cursor: params["cursor"],
             author_id: params["author_id"],
             from: params["from"],
             to: params["to"],
             type: params["type"],
             around_message_id: params["around_message_id"],
             limit: limit || 25
           ) do
      json(conn, %{
        data: Enum.map(page.data, &message_json/1),
        has_more: page.has_more,
        next_cursor: page.next_cursor,
        context: page.context
      })
    end
  end

  def mute(conn, %{"id" => id} = params) do
    muted = params["muted"] == true or params["muted"] == "true"

    with {:ok, room} <- fetch_room(id),
         {:ok, member} <-
           Chat.set_notifications_muted(room.id, conn.assigns.current_user_id, muted) do
      json(conn, %{data: %{notifications_muted: member.notifications_muted}})
    end
  end

  def archive(conn, %{"id" => id} = params) do
    archived = params["archived"] == true or params["archived"] == "true"

    with {:ok, member} <- Chat.set_archived(id, conn.assigns.current_user_id, archived) do
      json(conn, %{data: %{archived: not is_nil(member.archived_at)}})
    end
  end

  def hide(conn, %{"id" => id}) do
    with {:ok, _} <- Chat.hide_room(id, conn.assigns.current_user_id) do
      json(conn, %{data: %{hidden: true}})
    end
  end

  defp fetch_room(id) do
    case Chat.resolve_room(id) do
      nil -> {:error, :room_not_found}
      room -> {:ok, room}
    end
  end

  defp room_json(room, membership) do
    base = %{
      id: room.id,
      kind: room.kind,
      external_key: room.external_key,
      name: room.name,
      members:
        Enum.map(room.members || [], fn m ->
          %{
            user_id: m.user_id,
            role: m.role,
            display_name: m.display_name,
            avatar_url: m.avatar_url
          }
        end)
    }

    base = Map.put(base, :policy, Narada.Policy.effective(room, membership))

    if membership do
      Map.merge(base, %{
        unread_count: membership.unread_count,
        notifications_muted: membership.notifications_muted,
        archived: not is_nil(membership.archived_at)
      })
    else
      base
    end
  end

  defp message_json(m), do: Chat.message_json(m)

  defp history_options(params) do
    with {:ok, before} <- cursor_alias(params, "before", "before_sequence"),
         {:ok, after_sequence} <- cursor_alias(params, "after", "after_sequence"),
         {:ok, around} <- cursor_alias(params, "around", "around_sequence"),
         {:ok, limit} <- optional_integer(params, "limit", :invalid_limit),
         {:ok, generation} <- optional_integer(params, "generation", :invalid_generation) do
      cursors =
        Enum.reject([before: before, after: after_sequence, around: around], &is_nil(elem(&1, 1)))

      if length(cursors) <= 1 do
        {:ok, cursors ++ [limit: limit || 50, generation: generation]}
      else
        {:error, :invalid_cursor}
      end
    end
  end

  defp optional_integer(params, key, reason) do
    case params[key] do
      nil -> {:ok, nil}
      value when is_integer(value) and value >= 0 -> {:ok, value}
      value when is_binary(value) -> parse_nonnegative_integer(value, reason)
      _ -> {:error, reason}
    end
  end

  defp required_integer(params, key, reason) do
    case optional_integer(params, key, reason) do
      {:ok, value} when not is_nil(value) -> {:ok, value}
      _ -> {:error, reason}
    end
  end

  defp required_revision(params) do
    case required_integer(params, "expected_revision", :invalid_expected_revision) do
      {:ok, revision} when revision >= 1 -> {:ok, revision}
      _ -> {:error, :invalid_expected_revision}
    end
  end

  defp cursor_alias(params, key, alias_key) do
    with {:ok, value} <- optional_integer(params, key, :invalid_cursor),
         {:ok, alias_value} <- optional_integer(params, alias_key, :invalid_cursor) do
      cond do
        is_nil(value) -> {:ok, alias_value}
        is_nil(alias_value) or value == alias_value -> {:ok, value}
        true -> {:error, :invalid_cursor}
      end
    end
  end

  defp parse_nonnegative_integer(value, reason) do
    case Integer.parse(value) do
      {integer, ""} when integer >= 0 -> {:ok, integer}
      _ -> {:error, reason}
    end
  end

  defp required_uuid(params, key) do
    case Ecto.UUID.cast(params[key]) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_operation_id}
    end
  end

  defp required_body(%{"body" => body}) when is_binary(body), do: {:ok, body}
  defp required_body(_params), do: {:error, :invalid_payload}

  defp required_emoji(%{"emoji" => emoji}) when is_binary(emoji) and emoji != "", do: {:ok, emoji}
  defp required_emoji(_params), do: {:error, :invalid_reaction}

  defp required_boolean(params, key) do
    case params[key] do
      value when is_boolean(value) -> {:ok, value}
      _ -> {:error, :invalid_payload}
    end
  end
end
