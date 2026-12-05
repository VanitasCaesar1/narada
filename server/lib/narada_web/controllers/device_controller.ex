defmodule NaradaWeb.DeviceController do
  use NaradaWeb, :controller

  alias Narada.Devices

  def register(conn, params) do
    case Devices.register(conn.assigns.current_user_id, params) do
      {:ok, device} -> conn |> put_status(:created) |> json(%{data: device_json(device)})
      {:error, :device_revoked} -> error(conn, :forbidden, "device_revoked")
      {:error, changeset} -> changeset_error(conn, changeset)
    end
  end

  def index(conn, _params) do
    json(conn, %{data: Enum.map(Devices.list(conn.assigns.current_user_id), &device_json/1)})
  end

  def revoke(conn, %{"installation_id" => installation_id}) do
    case Devices.revoke_current(conn.assigns.current_user_id, installation_id) do
      {:ok, device} ->
        Devices.disconnect_device(device.id, "device_revoked")
        send_resp(conn, :no_content, "")

      {:error, :not_found} ->
        error(conn, :not_found, "not found")
    end
  end

  def revoke(conn, _params), do: error(conn, :unprocessable_entity, "installation_id is required")

  def checkpoint(conn, %{"installation_id" => installation_id} = params) do
    case Devices.checkpoint(conn.assigns.current_user_id, installation_id, params) do
      {:ok, device} -> json(conn, %{data: device_json(device)})
      {:error, :not_found} -> error(conn, :not_found, "not found")
      {:error, :invalid_checkpoint} -> error(conn, :unprocessable_entity, "invalid checkpoint")
    end
  end

  def checkpoint(conn, _params),
    do: error(conn, :unprocessable_entity, "installation_id is required")

  defp device_json(device) do
    %{
      id: device.id,
      installation_id: device.installation_id,
      platform: device.platform,
      metadata: device.metadata,
      active: is_nil(device.revoked_at),
      revoked_at: device.revoked_at,
      last_seen_at: device.last_seen_at,
      last_applied_sync_sequence: device.last_applied_sync_sequence,
      delivered_room_sequences: device.delivered_room_sequences
    }
  end

  defp changeset_error(conn, changeset) do
    conn
    |> put_status(:unprocessable_entity)
    |> json(%{error: %{code: 422, message: "invalid", fields: Keyword.keys(changeset.errors)}})
  end

  defp error(conn, status, message) do
    conn
    |> put_status(status)
    |> json(%{error: %{code: Plug.Conn.Status.code(status), message: message}})
  end
end
