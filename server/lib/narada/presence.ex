defmodule Narada.Presence do
  @moduledoc """
  Account presence intent and effective device status.

  Visibility rule: two users can see each other's presence while they share at least one
  room in which both are active members (not left or removed). A room being frozen, or
  either member hiding or archiving it, does not affect presence.
  """

  import Ecto.Query

  alias Narada.Chat
  alias Narada.Presence.Intent
  alias Narada.Repo
  alias NaradaWeb.Presence, as: DevicePresence

  @device_topic "internal:presence:devices"
  @events_topic "internal:presence:events"
  @intents ~w(online idle dnd offline)
  @activities ~w(active idle)
  @max_query Narada.Limits.presence_query_max_user_ids()

  def device_topic, do: @device_topic
  def events_topic, do: @events_topic
  def intents, do: @intents
  def activities, do: @activities
  def valid_intent?(intent), do: intent in @intents
  def valid_activity?(activity), do: activity in @activities

  def fetch_intent(user_id) do
    with {:ok, user_id} <- cast_uuid(user_id) do
      {:ok, Repo.get(Intent, user_id) |> intent_value(user_id)}
    end
  end

  def fetch_intents(user_ids) when is_list(user_ids) do
    with {:ok, user_ids} <- cast_user_ids(user_ids, :invalid_user_id) do
      rows =
        from(intent in Intent, where: intent.user_id in ^user_ids)
        |> Repo.all()
        |> Map.new(&{&1.user_id, intent_value(&1, &1.user_id)})

      {:ok,
       Map.new(user_ids, fn user_id ->
         {user_id, Map.get(rows, user_id, default_intent(user_id))}
       end)}
    end
  end

  def fetch_intents(_), do: {:error, :invalid_user_id}

  def upsert_intent(user_id, intent, expected_version)
      when intent in @intents and is_integer(expected_version) and expected_version >= 0 do
    with {:ok, user_id} <- cast_uuid(user_id) do
      result =
        Repo.transaction(fn ->
          current =
            from(row in Intent, where: row.user_id == ^user_id, lock: "FOR UPDATE")
            |> Repo.one()

          case current do
            nil when expected_version == 0 ->
              insert_intent(user_id, intent)

            %Intent{version: ^expected_version} = row ->
              update_intent(row, intent)

            _ ->
              Repo.rollback({:version_conflict, :reload})
          end
        end)

      case result do
        {:ok, row} ->
          Phoenix.PubSub.broadcast(
            Narada.PubSub,
            @events_topic,
            {:presence_intent_updated, user_id}
          )

          {:ok, intent_value(row, user_id)}

        {:error, {:version_conflict, :reload}} ->
          {:ok, current} = fetch_intent(user_id)
          {:error, {:version_conflict, current.intent, current.version}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  def upsert_intent(_user_id, intent, _version) when intent not in @intents,
    do: {:error, :invalid_intent}

  def upsert_intent(_user_id, _intent, _version), do: {:error, :invalid_version}

  def query(viewer_id, user_ids) do
    with {:ok, viewer_id} <- cast_uuid(viewer_id),
         {:ok, user_ids} <- query_user_ids(user_ids) do
      visible_ids = Chat.presence_visible_user_ids(viewer_id, user_ids)
      {:ok, statuses(visible_ids)}
    end
  end

  def statuses(user_ids) do
    {:ok, intents} = fetch_intents(user_ids)
    live = DevicePresence.list(@device_topic)

    Map.new(user_ids, fn user_id ->
      %{intent: intent, version: version} = Map.fetch!(intents, user_id)
      metas = get_in(live, [user_id, :metas]) || []

      {user_id,
       %{
         status: aggregate(intent, metas),
         intent: intent,
         version: version
       }}
    end)
  end

  def status(user_id), do: statuses([user_id]) |> Map.fetch!(user_id)

  def aggregate(_intent, []), do: "offline"
  def aggregate("offline", _metas), do: "offline"
  def aggregate("dnd", _metas), do: "dnd"
  def aggregate("idle", _metas), do: "idle"

  def aggregate("online", metas) do
    if Enum.any?(metas, &(activity(&1) == "active")), do: "online", else: "idle"
  end

  defp insert_intent(user_id, intent) do
    case %Intent{}
         |> Intent.changeset(%{user_id: user_id, intent: intent, version: 1})
         |> Repo.insert() do
      {:ok, row} -> row
      {:error, _changeset} -> Repo.rollback({:version_conflict, :reload})
    end
  end

  defp update_intent(row, intent) do
    case row
         |> Intent.changeset(%{intent: intent, version: row.version + 1})
         |> Repo.update() do
      {:ok, updated} -> updated
      {:error, changeset} -> Repo.rollback(changeset)
    end
  end

  defp query_user_ids(user_ids) when is_list(user_ids) do
    with {:ok, user_ids} <- cast_user_ids(user_ids, :invalid_user_ids),
         true <- length(user_ids) <= @max_query || {:error, :too_many_user_ids} do
      {:ok, user_ids}
    end
  end

  defp query_user_ids(_), do: {:error, :invalid_user_ids}

  @doc """
  Casts a list of user ids to lowercase UUID strings and removes duplicates: `{:ok, ids}`, or
  `{:error, reason}` when one is malformed.
  """
  def cast_user_ids(user_ids, reason) do
    user_ids
    |> Enum.reduce_while({:ok, []}, fn user_id, {:ok, ids} ->
      case Ecto.UUID.cast(user_id) do
        {:ok, id} -> {:cont, {:ok, [id | ids]}}
        :error -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, ids} -> {:ok, ids |> Enum.reverse() |> Enum.uniq()}
      error -> error
    end
  end

  defp cast_uuid(user_id) do
    case Ecto.UUID.cast(user_id) do
      {:ok, id} -> {:ok, id}
      :error -> {:error, :invalid_user_id}
    end
  end

  defp intent_value(nil, user_id), do: default_intent(user_id)

  defp intent_value(%Intent{} = row, _user_id) do
    %{user_id: row.user_id, intent: row.intent, version: row.version}
  end

  defp default_intent(user_id), do: %{user_id: user_id, intent: "online", version: 0}
  defp activity(meta), do: Map.get(meta, :activity) || Map.get(meta, "activity")
end
