defmodule NaradaWeb.DeviceJSON do
  @moduledoc "The `device` shape."

  alias Narada.Devices.Device
  alias Narada.Timestamp

  @type t :: %{
          id: String.t(),
          installation_id: String.t(),
          platform: String.t(),
          metadata: map(),
          active: boolean(),
          revoked_at: String.t() | nil,
          last_seen_at: String.t() | nil,
          delivered_room_sequences: [%{room_id: String.t(), sequence: integer()}]
        }

  @spec device(%Device{}) :: t()
  def device(%Device{} = device) do
    %{
      id: device.id,
      installation_id: device.installation_id,
      platform: device.platform,
      metadata: device.metadata,
      active: is_nil(device.revoked_at),
      revoked_at: Timestamp.encode(device.revoked_at),
      last_seen_at: Timestamp.encode(device.last_seen_at),
      delivered_room_sequences: delivered_room_sequences(device.delivered_room_sequences)
    }
  end

  # Stored as a map of room id to sequence; on the wire a list ordered by room id.
  defp delivered_room_sequences(stored) do
    for {room_id, sequence} <- Enum.sort(stored || %{}),
        do: %{room_id: room_id, sequence: sequence}
  end

  # `render/3` entry points.

  def show(%{device: device}), do: %{data: device(device)}
  def index(%{devices: devices}), do: %{data: Enum.map(devices, &device/1)}
end
