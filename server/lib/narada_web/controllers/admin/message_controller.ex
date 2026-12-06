defmodule NaradaWeb.Admin.MessageController do
  use NaradaWeb, :controller

  alias Narada.{Accounts, Chat}

  action_fallback NaradaWeb.FallbackController

  @types ~w(system text custom)

  def create(conn, %{"room_id" => room_id} = params) do
    with {:ok, room} <- fetch_room(room_id),
         {:ok, attrs} <- validate(params),
         {:ok, sender_id} <- sender_id(attrs.type, params["sender_subject"]),
         {:ok, message, status} <- Chat.send_server_message(room, sender_id, attrs) do
      conn
      |> put_status(if status == :created, do: 201, else: 200)
      |> put_view(json: NaradaWeb.MessageJSON)
      |> render(:show, message: message)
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

  defp validate(params) do
    type = Map.get(params, "type", "system")
    body = params["body"]
    custom = Map.get(params, "custom") || %{}
    silent = Map.get(params, "silent", type == "system")
    id = params["client_message_id"]

    errors =
      [
        {:client_message_id, is_binary(id) and match?({:ok, _}, Ecto.UUID.cast(id)),
         "must be a uuid"},
        {:type, type in @types, "must be system, text or custom"},
        {:body, is_nil(body) or is_binary(body), "must be a string"},
        {:custom, is_map(custom), "must be an object"},
        {:silent, is_boolean(silent), "must be a boolean"}
      ]
      |> Enum.reject(fn {_field, ok?, _message} -> ok? end)

    if errors == [] do
      {:ok,
       %{
         type: type,
         body: body,
         custom: custom,
         silent: silent,
         client_message_id: String.downcase(id)
       }}
    else
      changeset =
        Enum.reduce(errors, Ecto.Changeset.change({%{}, %{}}), fn {field, _ok, message}, cs ->
          Ecto.Changeset.add_error(cs, field, message)
        end)

      {:error, changeset}
    end
  end

  defp sender_id("system", _subject), do: {:ok, Accounts.system_user_id()}
  defp sender_id(_type, nil), do: {:error, :sender_required}

  defp sender_id(_type, subject) when is_binary(subject) do
    case Accounts.find_by_subject(subject) do
      {:ok, user} -> {:ok, user.id}
      {:error, _} -> {:error, :sender_not_member}
    end
  end

  defp sender_id(_type, _subject), do: {:error, :sender_required}
end
