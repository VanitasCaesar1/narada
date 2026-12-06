defmodule Narada.RoomSearchTest do
  use Narada.DataCase, async: true
  alias Narada.Chat.MessageParams.Send

  alias Narada.Chat

  test "paginates room-local results and filters by author and type with context" do
    first_author = Ecto.UUID.generate()
    second_author = Ecto.UUID.generate()

    room = direct_room_fixture(first_author, second_author)

    {:ok, first} = Chat.send_message(room.id, first_author, %Send{body: "needle one"})
    {:ok, second} = Chat.send_message(room.id, second_author, %Send{body: "needle two"})
    {:ok, _third} = Chat.send_message(room.id, first_author, %Send{body: "needle three"})

    assert {:ok, page} =
             Chat.search_messages_v1(room.id, second_author,
               query: "needle",
               author_id: first_author,
               type: "text",
               around_message_id: second.id,
               limit: 1
             )

    assert length(page.data) == 1
    assert page.has_more
    context_ids = Enum.map(page.context, & &1.id)
    assert first.id in context_ids
    assert second.id in context_ids

    assert {:ok, next_page} =
             Chat.search_messages_v1(room.id, second_author,
               query: "needle",
               author_id: first_author,
               cursor: page.next_cursor,
               limit: 1
             )

    assert Enum.map(next_page.data, & &1.id) == [first.id]
  end
end
