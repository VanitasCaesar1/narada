defmodule NaradaWeb.SyncJSON do
  @moduledoc """
  The `SyncPage` body of `GET /api/v1/sync`: `{data: {rooms, removals}, full_resync,
  next_cursor, has_more}`. It is a Log page: `next_cursor` is never null, and the client
  keeps paging while `has_more` is true.
  """

  alias NaradaWeb.RoomJSON

  @type removal :: %{id: String.t(), reason: String.t(), version: non_neg_integer()}

  @spec removal(%{id: String.t(), reason: String.t(), version: non_neg_integer()}) :: removal()
  def removal(%{id: id, reason: reason, version: version}),
    do: %{id: id, reason: reason, version: version}

  # `render/3` entry point.
  def show(%{result: result}) do
    %{
      data: %{
        rooms: Enum.map(result.rooms, &RoomJSON.room/1),
        removals: Enum.map(result.removals, &removal/1)
      },
      full_resync: result.full_resync,
      next_cursor: result.next_cursor,
      has_more: result.has_more
    }
  end
end
