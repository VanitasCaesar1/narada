defmodule Narada.Devices do
  @moduledoc "Registered installations and monotonic per-device reconciliation checkpoints."

  import Ecto.Query

  alias Narada.Devices.Device
  alias Narada.Repo

  def register(user_id, attrs) do
    installation_id = attrs["installation_id"]

    Repo.transaction(fn ->
      if revoked?(user_id, installation_id), do: Repo.rollback(:device_revoked)

      now = DateTime.utc_now()

      result =
        %Device{}
        |> Device.changeset(
          attrs
          |> Map.put("user_id", user_id)
          |> Map.put("last_seen_at", now)
        )
        |> Repo.insert(
          on_conflict:
            {:replace, [:platform, :push_token, :metadata, :last_seen_at, :updated_at]},
          conflict_target: [:user_id, :installation_id],
          returning: true
        )

      case result do
        {:ok, device} -> device
        {:error, changeset} -> Repo.rollback(changeset)
      end
    end)
  end

  defp revoked?(user_id, installation_id) when is_binary(installation_id) do
    Repo.one(
      from device in Device,
        where:
          device.user_id == ^user_id and device.installation_id == ^installation_id and
            not is_nil(device.revoked_at),
        select: true,
        lock: "FOR UPDATE"
    ) == true
  end

  defp revoked?(_user_id, _installation_id), do: false

  def list(user_id) do
    from(device in Device,
      where: device.user_id == ^user_id,
      order_by: [desc: device.updated_at]
    )
    |> Repo.all()
  end

  def active?(device_id, user_id) do
    with {:ok, device_id} <- Ecto.UUID.cast(device_id),
         {:ok, user_id} <- Ecto.UUID.cast(user_id) do
      Repo.exists?(
        from device in Device,
          where:
            device.id == ^device_id and device.user_id == ^user_id and is_nil(device.revoked_at)
      )
    else
      _ -> false
    end
  end

  def disconnect_user(user_id, reason) do
    from(device in Device,
      where: device.user_id == ^user_id and is_nil(device.revoked_at),
      select: device.id
    )
    |> Repo.all()
    |> Enum.each(fn device_id ->
      NaradaWeb.Endpoint.broadcast("device_socket:#{device_id}", "disconnect", %{
        reason: reason
      })
    end)

    :ok
  end

  def disconnect_device(device_id, reason) do
    NaradaWeb.Endpoint.broadcast("device_socket:#{device_id}", "disconnect", %{reason: reason})
  end

  def revoke_current(user_id, installation_id) do
    case Repo.get_by(Device, user_id: user_id, installation_id: installation_id) do
      nil ->
        {:error, :device_not_found}

      %Device{revoked_at: revoked_at} = device when not is_nil(revoked_at) ->
        {:ok, device}

      device ->
        device
        |> Device.changeset(%{revoked_at: DateTime.utc_now(), push_token: nil})
        |> Repo.update()
    end
  end

  def checkpoint(user_id, installation_id, attrs) do
    Repo.transaction(fn ->
      device =
        Repo.one(
          from device in Device,
            where:
              device.user_id == ^user_id and device.installation_id == ^installation_id and
                is_nil(device.revoked_at),
            lock: "FOR UPDATE"
        )

      if is_nil(device), do: Repo.rollback(:device_not_found)

      sync_sequence = attrs["last_applied_sync_sequence"] || device.last_applied_sync_sequence
      room_sequences = attrs["delivered_room_sequences"] || %{}

      with true <-
             is_integer(sync_sequence) and sync_sequence >= device.last_applied_sync_sequence,
           {:ok, merged} <- merge_room_sequences(device.delivered_room_sequences, room_sequences),
           true <- sync_sequence <= Narada.Sync.current_sequence(user_id) do
        device
        |> Device.changeset(%{
          last_applied_sync_sequence: sync_sequence,
          delivered_room_sequences: merged,
          last_seen_at: DateTime.utc_now()
        })
        |> Repo.update!()
      else
        _ -> Repo.rollback(:invalid_checkpoint)
      end
    end)
  end

  def mark_room_delivered(device_id, user_id, room_id, sequence)
      when is_integer(sequence) and sequence >= 0 do
    Repo.transaction(fn ->
      device =
        Repo.one(
          from device in Device,
            where:
              device.id == ^device_id and device.user_id == ^user_id and
                is_nil(device.revoked_at),
            lock: "FOR UPDATE"
        )

      if is_nil(device), do: Repo.rollback(:device_not_found)

      current = Map.get(device.delivered_room_sequences || %{}, room_id, 0)

      device
      |> Device.changeset(%{
        delivered_room_sequences:
          Map.put(device.delivered_room_sequences || %{}, room_id, max(current, sequence)),
        last_seen_at: DateTime.utc_now()
      })
      |> Repo.update!()
    end)
  end

  def mark_room_delivered(_device_id, _user_id, _room_id, _sequence),
    do: {:error, :invalid_checkpoint}

  defp merge_room_sequences(current, incoming) when is_map(incoming) do
    Enum.reduce_while(incoming, {:ok, current || %{}}, fn {room_id, sequence}, {:ok, merged} ->
      old = Map.get(merged, room_id, 0)

      if match?({:ok, _}, Ecto.UUID.cast(room_id)) and is_integer(sequence) and sequence >= old do
        {:cont, {:ok, Map.put(merged, room_id, sequence)}}
      else
        {:halt, {:error, :invalid_checkpoint}}
      end
    end)
  end

  defp merge_room_sequences(_current, _incoming), do: {:error, :invalid_checkpoint}
end
