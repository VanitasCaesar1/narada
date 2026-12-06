defmodule NaradaWeb.InboxJSON do
  @moduledoc """
  The payloads of the `inbox:` topic: `inbox.updated` and `inbox.removed`.

  `inbox.updated` is `{reason, message_id, room}`: `room` is the room object (with its
  `version`) and `message_id` is the hidden message for reason `message.hidden`, `nil`
  otherwise. `inbox.removed` is `{id, reason, version}` with `reason` `left` or `hidden`, the
  same values as `removals[].reason` of `/sync`.
  """

  alias NaradaWeb.RoomJSON

  @type updated :: %{reason: String.t(), message_id: String.t() | nil, room: RoomJSON.t()}
  @type removed :: %{id: String.t(), reason: String.t(), version: non_neg_integer()}

  @spec updated(RoomJSON.row(), String.t(), String.t() | nil) :: updated()
  def updated(row, reason, message_id),
    do: %{reason: reason, message_id: message_id, room: RoomJSON.room(row)}

  @spec removed(String.t(), String.t(), non_neg_integer()) :: removed()
  def removed(room_id, reason, version), do: %{id: room_id, reason: reason, version: version}
end
