defmodule NaradaWeb.Admin.MessageController do
  use NaradaWeb, :controller

  alias Narada.{Accounts, Chat}
  alias Narada.Chat.MessageParams.Send
  alias NaradaWeb.Params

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
    case Chat.get_room(room_id) do
      %Chat.Room{} = room -> {:ok, room}
      nil -> {:error, :room_not_found}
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
        # `Ecto.UUID.cast/1` also takes any 16-byte binary, so the format is checked here.
        {:client_message_id, is_binary(id) and Params.uuid?(String.downcase(id)),
         "must be a uuid"},
        {:type, type in @types, "must be system, text or custom"},
        {:body, is_nil(body) or (is_binary(body) and Params.nul_free?(body)), "must be a string"},
        {:custom, is_map(custom) and Params.nul_free?(custom), "must be an object"},
        {:silent, is_boolean(silent), "must be a boolean"}
      ]
      |> Enum.reject(fn {_field, ok?, _message} -> ok? end)

    if errors == [] do
      {:ok,
       %Send{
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
    # PostgreSQL refuses a NUL character in a query parameter.
    with true <- Params.nul_free?(subject),
         {:ok, user} <- Accounts.find_by_subject(subject) do
      {:ok, user.id}
    else
      _ -> {:error, :sender_not_member}
    end
  end

  defp sender_id(_type, _subject), do: {:error, :sender_required}
end
