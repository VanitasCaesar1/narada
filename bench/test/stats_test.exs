defmodule Bench.StatsTest do
  use ExUnit.Case, async: true

  alias Bench.Stats

  describe "percentile/2" do
    test "uses the nearest rank" do
      sorted = Enum.to_list(1..100)
      assert Stats.percentile(sorted, 50) == 50
      assert Stats.percentile(sorted, 95) == 95
      assert Stats.percentile(sorted, 99) == 99
      assert Stats.percentile(sorted, 100) == 100
      assert Stats.percentile(sorted, 0) == 1
    end

    test "rounds the rank up" do
      assert Stats.percentile([10, 20, 30, 40], 50) == 20
      assert Stats.percentile([10, 20, 30], 50) == 20
      assert Stats.percentile([10, 20, 30], 99) == 30
    end

    test "one value is every percentile, an empty list has none" do
      assert Stats.percentile([5], 99) == 5
      assert Stats.percentile([], 50) == nil
    end
  end

  test "summary sorts its input" do
    summary = Stats.summary([3, 1, 2, 5, 4])
    assert %{"count" => 5, "median" => 3, "p95" => 5, "p99" => 5, "max" => 5} = summary
    assert Stats.summary([])["median"] == nil
  end

  describe "delivery/2" do
    defp arrivals(map), do: fn key -> Map.get(map, key) end

    test "one sample per receiver, in milliseconds" do
      sends = [{"m1", 1_000, ["a", "b"]}]
      arrived = arrivals(%{{"m1", "a"} => 6_000, {"m1", "b"} => 11_000})

      result = Stats.delivery(sends, arrived)

      assert Enum.sort(result.samples) == [5.0, 10.0]
      assert result.undelivered == 0
      assert result.messages == 1
    end

    test "a message a receiver never got is undelivered, once" do
      sends = [{"m1", 0, ["a", "b", "c"]}, {"m2", 0, ["a"]}]
      arrived = arrivals(%{{"m1", "a"} => 2_000, {"m2", "a"} => 3_000})

      result = Stats.delivery(sends, arrived)

      assert result.undelivered == 1
      assert result.messages == 2
      # The receivers that did get m1 still give samples.
      assert Enum.sort(result.samples) == [2.0, 3.0]
    end

    test "an arrival after 10 seconds is undelivered and gives no sample" do
      late = Stats.delivery_window_us() + 1
      sends = [{"m1", 0, ["a"]}, {"m2", 0, ["a"]}]
      arrived = arrivals(%{{"m1", "a"} => late, {"m2", "a"} => Stats.delivery_window_us()})

      result = Stats.delivery(sends, arrived)

      assert result.undelivered == 1
      assert result.samples == [10_000.0]
    end

    test "no sends, no samples" do
      assert Stats.delivery([], arrivals(%{})) == %{samples: [], undelivered: 0, messages: 0}
    end
  end
end
