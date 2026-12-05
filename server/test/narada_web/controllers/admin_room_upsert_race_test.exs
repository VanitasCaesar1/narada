defmodule NaradaWeb.Admin.RoomUpsertRaceTest do
  # Each task needs its own connection, so the sandbox runs in :auto mode and the test
  # cleans up after itself.
  use Narada.DataCase, async: false

  alias Narada.Chat
  alias Narada.Chat.Room

  test "two concurrent first upserts produce one room and no error" do
    Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
    key = "race-#{System.unique_integer([:positive])}"

    params = %{
      "kind" => "group",
      "members" => [%{"subject" => "race-root", "role" => "admin"}, %{"subject" => "race-pat"}]
    }

    on_exit(fn ->
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :auto)
      Repo.delete_all(from r in Room, where: r.external_key == ^key)
      Ecto.Adapters.SQL.Sandbox.mode(Repo, :manual)
    end)

    results =
      1..2
      |> Enum.map(fn _ -> Task.async(fn -> Chat.upsert_room_by_key(key, params) end) end)
      |> Task.await_many(15_000)

    assert Enum.all?(results, &match?({:ok, %Room{}, _}, &1))

    assert results |> Enum.map(fn {:ok, _, status} -> status end) |> Enum.sort() == [
             :created,
             :updated
           ]

    assert Repo.aggregate(from(r in Room, where: r.external_key == ^key), :count) == 1
  end
end
