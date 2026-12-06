defmodule NaradaWeb.DeviceController do
  use NaradaWeb, :controller

  alias Narada.Devices
  alias NaradaWeb.{DeviceJSON, Params}

  action_fallback NaradaWeb.FallbackController

  def register(conn, params) do
    case Devices.register(conn.assigns.current_user_id, params) do
      {:ok, device} -> conn |> put_view(json: DeviceJSON) |> render(:show, device: device)
      {:error, _reason} = error -> error
    end
  end

  def index(conn, _params) do
    conn
    |> put_view(json: DeviceJSON)
    |> render(:index, devices: Devices.list(conn.assigns.current_user_id))
  end

  def revoke(conn, %{"installation_id" => installation_id}) do
    case Devices.revoke_current(conn.assigns.current_user_id, installation_id) do
      {:ok, device} ->
        Devices.disconnect_device(device.id, "device_revoked")
        send_resp(conn, :no_content, "")

      {:error, _reason} = error ->
        error
    end
  end

  def revoke(_conn, _params), do: {:error, :invalid_installation_id}

  def checkpoint(conn, _params) do
    body = conn.body_params

    with {:ok, installation_id} <-
           Params.fetch(body, "installation_id", :string,
             required: true,
             min: 1,
             max: 128,
             reason: :invalid_installation_id
           ),
         {:ok, device} <- Devices.checkpoint(conn.assigns.current_user_id, installation_id, body) do
      conn |> put_view(json: DeviceJSON) |> render(:show, device: device)
    end
  end
end
