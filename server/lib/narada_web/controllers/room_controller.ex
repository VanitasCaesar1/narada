defmodule NaradaWeb.RoomController do
  use NaradaWeb, :controller
  alias Narada.Chat
  alias Narada.Ledger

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

    case Chat.resolve_room(id) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})

      room ->
        if Chat.member?(room.id, user_id) do
          membership = Chat.get_member(room.id, user_id)
          json(conn, %{data: room_json(room, membership)})
        else
          conn |> put_status(:forbidden) |> json(%{error: %{code: 403, message: "forbidden"}})
        end
    end
  end

  def send_message(conn, %{"id" => id} = params) do
    case Chat.resolve_room(id) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})

      room ->
        attrs =
          Map.take(params, [
            "body",
            "type",
            "custom",
            "silent",
            "reply_to_id",
            "client_message_id"
          ])

        case Chat.send_message(room.id, conn.assigns.current_user_id, attrs) do
          {:ok, msg} ->
            conn |> put_status(:created) |> json(%{data: message_json(msg)})

          {:error, reason} when reason in [:not_permitted, :expired, :send_blocked, :frozen] ->
            error(conn, :forbidden, Atom.to_string(reason))

          {:error, :forbidden} ->
            conn |> put_status(:forbidden) |> json(%{error: %{code: 403, message: "forbidden"}})

          {:error, _} ->
            conn
            |> put_status(:unprocessable_entity)
            |> json(%{error: %{code: 422, message: "invalid"}})
        end
    end
  end

  def history(conn, %{"id" => id} = params) do
    with room when not is_nil(room) <- Chat.resolve_room(id),
         {:ok, opts} <- history_options(params),
         {:ok, page} <- Ledger.history(room.id, conn.assigns.current_user_id, opts) do
      json(conn, %{
        data: Enum.map(page.data, &message_json/1),
        has_more: page.has_more,
        next_before_sequence: page.next_before_sequence,
        next_after_sequence: page.next_after_sequence,
        history_start_sequence: page.history_start_sequence
      })
    else
      nil -> error(conn, :not_found)
      {:error, :not_found} -> error(conn, :not_found)
      {:error, :forbidden} -> error(conn, :forbidden)
      {:error, :invalid_cursor} -> error(conn, :bad_request, "invalid cursor")
      {:error, {:history_floor, floor}} -> floor_error(conn, "history_floor", floor)
      {:error, {:after_high_water, high_water}} -> high_water_error(conn, high_water)
    end
  end

  def replay(conn, %{"id" => id} = params) do
    with room when not is_nil(room) <- Chat.resolve_room(id),
         {:ok, after_sequence} <- required_integer(params, "after_sequence"),
         {:ok, limit} <- optional_integer(params, "limit"),
         {:ok, generation} <- optional_integer(params, "generation"),
         {:ok, page} <-
           Ledger.replay(room.id, conn.assigns.current_user_id, after_sequence,
             limit: limit || 50,
             generation: generation
           ) do
      json(conn, page)
    else
      nil ->
        error(conn, :not_found)

      {:error, :not_found} ->
        error(conn, :not_found)

      {:error, :forbidden} ->
        error(conn, :forbidden)

      {:error, :invalid_cursor} ->
        error(conn, :bad_request, "invalid cursor")

      {:error, {:event_floor, floor}} ->
        floor_error(conn, "event_floor", floor)

      {:error, {:after_high_water, high_water}} ->
        conn
        |> put_status(:unprocessable_entity)
        |> json(%{
          error: %{code: 422, message: "after_sequence exceeds high water"},
          high_water_sequence: high_water
        })
    end
  end

  def edit_message(conn, %{"id" => id, "message_id" => message_id} = params) do
    with room when not is_nil(room) <- Chat.resolve_room(id),
         {:ok, expected_revision} <- required_revision(params),
         {:ok, operation_id} <- required_uuid(params, "operation_id"),
         body when is_binary(body) <- params["body"],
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
    else
      nil -> error(conn, :not_found)
      false -> error(conn, :bad_request, "invalid body")
      {:error, reason} -> mutation_error(conn, reason)
      _ -> error(conn, :bad_request, "invalid body")
    end
  end

  def delete_message(conn, %{"id" => id, "message_id" => message_id} = params) do
    with room when not is_nil(room) <- Chat.resolve_room(id),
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
    else
      nil -> error(conn, :not_found)
      {:error, reason} -> mutation_error(conn, reason)
    end
  end

  def set_reaction(conn, %{"id" => id, "message_id" => message_id} = params) do
    with room when not is_nil(room) <- Chat.resolve_room(id),
         {:ok, operation_id} <- required_uuid(params, "operation_id"),
         emoji when is_binary(emoji) and emoji != "" <- params["emoji"],
         present when is_boolean(present) <- params["present"],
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
    else
      nil -> error(conn, :not_found)
      {:error, reason} -> mutation_error(conn, reason)
      _ -> error(conn, :bad_request, "invalid reaction")
    end
  end

  def read(conn, %{"id" => id, "message_id" => message_id}) do
    case Chat.resolve_room(id) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})

      room ->
        case Chat.mark_read(message_id, conn.assigns.current_user_id, room.id) do
          {:ok, receipt} ->
            membership = Chat.get_member(room.id, conn.assigns.current_user_id)

            json(conn, %{
              data: %{
                room_id: room.id,
                message_id: message_id,
                read: true,
                read_at: receipt.read_at,
                unread_count: membership.unread_count,
                last_read_sequence: membership.last_read_sequence,
                high_water_sequence: room.high_water_sequence
              }
            })

          {:error, :not_found} ->
            conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})

          {:error, :forbidden} ->
            conn |> put_status(:forbidden) |> json(%{error: %{code: 403, message: "forbidden"}})
        end
    end
  end

  def read(conn, _params) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: %{code: 422, message: "message_id is required"}})
  end

  def search_v1(conn, %{"id" => id} = params) do
    with room when not is_nil(room) <- Chat.resolve_room(id),
         {:ok, limit} <- optional_integer(params, "limit"),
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
    else
      nil -> error(conn, :not_found)
      {:error, :not_found} -> error(conn, :not_found)
      {:error, :forbidden} -> error(conn, :forbidden)
      {:error, :invalid_around_message} -> error(conn, :not_found, "around message not found")
      {:error, _reason} -> error(conn, :bad_request, "invalid search")
    end
  end

  def mute(conn, %{"id" => id} = params) do
    case Chat.resolve_room(id) do
      nil ->
        conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})

      room ->
        muted = params["muted"] == true or params["muted"] == "true"

        case Chat.set_notifications_muted(room.id, conn.assigns.current_user_id, muted) do
          {:ok, member} ->
            json(conn, %{data: %{notifications_muted: member.notifications_muted}})

          {:error, :not_permitted} ->
            error(conn, :forbidden, "not_permitted")

          {:error, :forbidden} ->
            conn |> put_status(:forbidden) |> json(%{error: %{code: 403, message: "forbidden"}})

          {:error, :not_found} ->
            conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})
        end
    end
  end

  def archive(conn, %{"id" => id} = params) do
    archived = params["archived"] == true or params["archived"] == "true"

    case Chat.set_archived(id, conn.assigns.current_user_id, archived) do
      {:ok, member} ->
        json(conn, %{data: %{archived: not is_nil(member.archived_at)}})

      {:error, :not_permitted} ->
        error(conn, :forbidden, "not_permitted")

      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{error: %{code: 403, message: "forbidden"}})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})
    end
  end

  def hide(conn, %{"id" => id}) do
    case Chat.hide_room(id, conn.assigns.current_user_id) do
      {:ok, _} ->
        json(conn, %{data: %{hidden: true}})

      {:error, :not_permitted} ->
        error(conn, :forbidden, "not_permitted")

      {:error, :forbidden} ->
        conn |> put_status(:forbidden) |> json(%{error: %{code: 403, message: "forbidden"}})

      {:error, :not_found} ->
        conn |> put_status(:not_found) |> json(%{error: %{code: 404, message: "not found"}})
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
         {:ok, limit} <- optional_integer(params, "limit"),
         {:ok, generation} <- optional_integer(params, "generation") do
      cursors =
        Enum.reject([before: before, after: after_sequence, around: around], &is_nil(elem(&1, 1)))

      if length(cursors) <= 1 do
        {:ok, cursors ++ [limit: limit || 50, generation: generation]}
      else
        {:error, :invalid_cursor}
      end
    end
  end

  defp optional_integer(params, key) do
    case params[key] do
      nil -> {:ok, nil}
      value when is_integer(value) and value >= 0 -> {:ok, value}
      value when is_binary(value) -> parse_nonnegative_integer(value)
      _ -> {:error, :invalid_cursor}
    end
  end

  defp required_integer(params, key) do
    with {:ok, value} when not is_nil(value) <- optional_integer(params, key) do
      {:ok, value}
    else
      _ -> {:error, :invalid_cursor}
    end
  end

  defp required_revision(params) do
    case required_integer(params, "expected_revision") do
      {:ok, revision} when revision >= 1 -> {:ok, revision}
      _ -> {:error, :invalid_cursor}
    end
  end

  defp cursor_alias(params, key, alias_key) do
    with {:ok, value} <- optional_integer(params, key),
         {:ok, alias_value} <- optional_integer(params, alias_key) do
      cond do
        is_nil(value) -> {:ok, alias_value}
        is_nil(alias_value) or value == alias_value -> {:ok, value}
        true -> {:error, :invalid_cursor}
      end
    end
  end

  defp parse_nonnegative_integer(value) do
    case Integer.parse(value) do
      {integer, ""} when integer >= 0 -> {:ok, integer}
      _ -> {:error, :invalid_cursor}
    end
  end

  defp required_uuid(params, key) do
    case Ecto.UUID.cast(params[key]) do
      {:ok, uuid} -> {:ok, uuid}
      :error -> {:error, :invalid_operation_id}
    end
  end

  defp mutation_error(conn, {:stale_revision, revision}) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: %{code: 409, message: "stale revision"},
      current_revision: revision
    })
  end

  defp mutation_error(conn, :operation_conflict), do: error(conn, :conflict, "operation conflict")
  defp mutation_error(conn, :forbidden), do: error(conn, :forbidden)

  defp mutation_error(conn, reason)
       when reason in [:not_permitted, :expired, :send_blocked, :frozen],
       do: error(conn, :forbidden, Atom.to_string(reason))

  defp mutation_error(conn, :not_found), do: error(conn, :not_found)

  defp mutation_error(conn, :invalid_operation_id),
    do: error(conn, :bad_request, "invalid operation id")

  defp mutation_error(conn, reason)
       when reason in [:already_deleted, :managed, :too_old],
       do: error(conn, :unprocessable_entity, Atom.to_string(reason))

  defp mutation_error(conn, _reason), do: error(conn, :unprocessable_entity, "invalid")

  defp floor_error(conn, name, floor) do
    conn
    |> put_status(:conflict)
    |> json(%{
      error: %{code: 409, message: "requested sequence is below #{name}"},
      floor_sequence: floor
    })
  end

  defp high_water_error(conn, high_water) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{
      error: %{code: 422, message: "requested sequence exceeds high water"},
      high_water_sequence: high_water
    })
  end

  defp error(conn, status, message \\ nil) do
    code = Plug.Conn.Status.code(status)
    message = message || Atom.to_string(status)
    conn |> put_status(status) |> json(%{error: %{code: code, message: message}})
  end
end
