defmodule Bench.RoomMixTest do
  use ExUnit.Case, async: true

  alias Bench.RoomMix

  defp users_of(rooms), do: rooms |> Enum.flat_map(&elem(&1, 1)) |> Enum.sort()

  for users <- [2, 3, 4, 5, 7, 10, 11, 23, 50, 101, 1_000, 25_000] do
    test "puts each of #{users} users in exactly one room" do
      rooms = RoomMix.plan(unquote(users))
      assert users_of(rooms) == Enum.to_list(0..(unquote(users) - 1))
    end

    test "keeps room sizes valid for #{users} users" do
      for {kind, members} <- RoomMix.plan(unquote(users)) do
        case kind do
          :direct -> assert length(members) == 2
          :group -> assert length(members) in 3..20
        end
      end
    end
  end

  test "about 70 % of the users are in direct chats" do
    mix = 1_000 |> RoomMix.plan() |> RoomMix.summarize()

    assert mix["direct_users"] == 700
    assert mix["group_users"] == 300
    assert mix["direct_rooms"] == 350
    assert mix["direct_user_share"] == 0.7
    assert mix["group_size_min"] >= 3
    assert mix["group_size_max"] <= 20
  end

  test "a small run keeps the share close to 70 %" do
    mix = 50 |> RoomMix.plan() |> RoomMix.summarize()
    assert mix["direct_users"] == 34
    assert mix["group_users"] == 16
  end

  test "the same seed gives the same plan, another seed another split of the groups" do
    assert RoomMix.plan(500, 1) == RoomMix.plan(500, 1)
    assert RoomMix.plan(500, 1) != RoomMix.plan(500, 2)
  end

  test "two users are one direct room" do
    assert RoomMix.plan(2) == [{:direct, [0, 1]}]
  end

  test "summarize counts rooms and users" do
    rooms = [{:direct, [0, 1]}, {:group, [2, 3, 4]}, {:group, [5, 6, 7, 8]}]

    assert RoomMix.summarize(rooms) == %{
             "direct_rooms" => 1,
             "group_rooms" => 2,
             "direct_users" => 2,
             "group_users" => 7,
             "group_size_min" => 3,
             "group_size_max" => 4,
             "direct_user_share" => 0.2222
           }
  end
end
