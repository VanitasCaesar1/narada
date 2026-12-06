defmodule NaradaWeb.RoomController do
  use NaradaWeb, :controller
  alias Narada.Chat
  alias Narada.Ledger
  alias NaradaWeb.{MessageJSON, Params, RoomEventJSON, RoomJSON}

  action_fallback NaradaWeb.FallbackController

  plug NaradaWeb.Plugs.RateLimit, [action: :send] when action in [:send_message]
  plug NaradaWeb.Plugs.RateLimit, [action: :reaction] when action in [:set_reaction]

  def inbox(conn, _params) do
    with {:ok, archived} <-
           Params.fetch(conn.query_params, "archived", :boolean,
             source: :query,
             default: false,
             reason: :invalid_filter
           ) do
      rows = Chat.list_inbox(conn.assigns.current_user_id, archived: archived)
      conn |> put_view(json: RoomJSON) |> render(:index, rooms: rows)
    end
  end

  def show(conn, %{"room_id" => id}) do
    user_id = conn.assigns.current_user_id

    with {:ok, room} <- fetch_room(id),
         %Chat.RoomMember{} = membership <-
           Chat.get_member(room.id, user_id) || {:error, :not_member} do
      conn |> put_view(json: RoomJSON) |> render(:show, row: Chat.room_row(room, membership))
    end
  end

  def send_message(conn, %{"room_id" => id} = params) do
    attrs =
      Map.take(params, ["body", "type", "custom", "silent", "reply_to_id", "client_message_id"])

    with {:ok, room} <- fetch_room(id),
         {:ok, msg} <- Chat.send_message(room.id, conn.assigns.current_user_id, attrs) do
      conn
      |> put_status(:created)
      |> put_view(json: MessageJSON)
      |> render(:show, message: msg)
    end
  end

  def history(conn, %{"room_id" => id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, opts} <- history_options(params),
         {:ok, page} <- Ledger.history(room.id, conn.assigns.current_user_id, opts) do
      conn |> put_view(json: MessageJSON) |> render(:history, page: page)
    end
  end

  def replay(conn, %{"room_id" => id} = params) do
    with {:ok, room} <- fetch_room(id),
         {:ok, after_sequence} <- required_integer(params, "after_sequence", :invalid_cursor),
         {:ok, limit} <- optional_integer(params, "limit", :invalid_limit),
         {:ok, generation} <- optional_integer(params, "generation", :invalid_generation),
         {:ok, page} <-
           Ledger.replay(room.id, conn.assigns.current_user_id, after_sequence,
             limit: limit || 50,
             generation: generation
           ) do
      conn |> put_view(json: RoomEventJSON) |> render(:index, page: page)
    end
  end

  def edit_message(conn, %{"room_id" => id, "message_id" => message_id} = params) do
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
      conn |> put_view(json: MessageJSON) |> render(:show, message: message)
    end
  end

  def delete_message(conn, %{"room_id" => id, "message_id" => message_id} = params) do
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
      conn |> put_view(json: MessageJSON) |> render(:show, message: message)
    end
  end

  def set_reaction(conn, %{"room_id" => id, "message_id" => message_id} = params) do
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
      conn
      |> put_view(json: MessageJSON)
      |> render(:reaction_set, state: state, present: present)
    end
  end

  def read(conn, %{"room_id" => id} = params) do
    # The target message follows the path rule: missing, malformed or unknown is
    # `message_not_found`, after the room and membership checks.
    message_id =
      case Params.fetch(params, "message_id", :uuid, required: true, reason: :message_not_found) do
        {:ok, message_id} -> message_id
        {:error, _reason} -> nil
      end

    with {:ok, room} <- fetch_room(id),
         {:ok, receipt} <- Chat.mark_read(message_id, conn.assigns.current_user_id, room.id) do
      state = Chat.read_state(receipt, room.id, conn.assigns.current_user_id)
      conn |> put_view(json: RoomJSON) |> render(:read, state: state)
    end
  end

  def search_v1(conn, %{"room_id" => id} = params) do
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
      conn |> put_view(json: MessageJSON) |> render(:search, page: page)
    end
  end

  @preference_keys %{
    "notifications_muted" => :notifications_muted,
    "archived" => :archived
  }

  def update_me(conn, %{"room_id" => id}) do
    with {:ok, prefs} <- preferences(conn.body_params),
         {:ok, room} <- fetch_room(id),
         {:ok, member} <-
           Chat.update_member_preferences(room.id, conn.assigns.current_user_id, prefs) do
      conn |> put_view(json: RoomJSON) |> render(:preferences, member: member)
    end
  end

  def hide(conn, %{"room_id" => id}) do
    with {:ok, _member} <- Chat.hide_room(id, conn.assigns.current_user_id) do
      json(conn, %{data: %{hidden: true}})
    end
  end

  # At least one known key, every value a JSON boolean.
  defp preferences(body) do
    keys = Map.keys(body)

    if keys != [] and Enum.all?(keys, &is_map_key(@preference_keys, &1)) do
      Enum.reduce_while(body, {:ok, %{}}, fn {key, _value}, {:ok, acc} ->
        case Params.fetch(body, key, :boolean, required: true, reason: :invalid_preferences) do
          {:ok, value} -> {:cont, {:ok, Map.put(acc, @preference_keys[key], value)}}
          {:error, _reason} = error -> {:halt, error}
        end
      end)
    else
      {:error, :invalid_preferences}
    end
  end

  defp fetch_room(id) do
    case Chat.get_room(id) do
      nil -> {:error, :room_not_found}
      room -> {:ok, room}
    end
  end

  # Only the `*_sequence` cursors exist; the short names are not aliases.
  defp history_options(params) do
    with :ok <- reject_cursor_aliases(params),
         {:ok, before} <- optional_integer(params, "before_sequence", :invalid_cursor),
         {:ok, after_sequence} <- optional_integer(params, "after_sequence", :invalid_cursor),
         {:ok, around} <- optional_integer(params, "around_sequence", :invalid_cursor),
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

  defp reject_cursor_aliases(params) do
    if Enum.any?(~w(before after around), &Map.has_key?(params, &1)),
      do: {:error, :invalid_cursor},
      else: :ok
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
