defmodule NaradaWeb.ReceiptJSON do
  @moduledoc """
  The `receipt` and `watermark` shapes.

  A receipt is one member's delivery and read time for one message. It appears in
  `message.receipts` and in the `receipt.delivered` event. A watermark is a member's read
  position in a room, in the room join reply's `read_watermarks` and in `receipt.read`.
  """

  alias Narada.Chat.Receipt
  alias Narada.Timestamp

  @type t :: %{
          room_id: String.t(),
          message_id: String.t(),
          user_id: String.t(),
          delivered_at: String.t() | nil,
          read_at: String.t() | nil
        }

  @type watermark :: %{room_id: String.t(), user_id: String.t(), last_read_sequence: integer()}

  @doc "The receipt of a message in `room_id`."
  @spec receipt(%Receipt{}, String.t()) :: t()
  def receipt(%Receipt{} = receipt, room_id) do
    %{
      room_id: room_id,
      message_id: receipt.message_id,
      user_id: receipt.user_id,
      delivered_at: Timestamp.encode(receipt.delivered_at),
      read_at: Timestamp.encode(receipt.read_at)
    }
  end

  @doc """
  A read position. Takes anything with `room_id`, `user_id` and `last_read_sequence`, such as
  a `Narada.Chat.RoomMember`.
  """
  @spec watermark(%{room_id: String.t(), user_id: String.t(), last_read_sequence: integer()}) ::
          watermark()
  def watermark(%{room_id: room_id, user_id: user_id, last_read_sequence: sequence}) do
    %{room_id: room_id, user_id: user_id, last_read_sequence: sequence}
  end
end
