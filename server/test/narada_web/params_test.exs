defmodule NaradaWeb.ParamsTest do
  use ExUnit.Case, async: true

  alias NaradaWeb.Params

  @uuid "0b6b3c5e-2f1d-4a7e-9a1b-3c2d1e0f9a8b"

  defp fetch(params, type, opts \\ []),
    do: Params.fetch(params, "k", type, Keyword.put_new(opts, :reason, :bad))

  test "an absent key is the default, or an error when required" do
    assert fetch(%{}, :boolean) == {:ok, nil}
    assert fetch(%{}, :boolean, default: false) == {:ok, false}
    assert fetch(%{}, :boolean, required: true) == {:error, :bad}
  end

  test "null is refused in every position" do
    for type <- [:uuid, :boolean, :integer, :string, :map] do
      assert fetch(%{"k" => nil}, type) == {:error, :bad}
    end
  end

  test "a string with invalid UTF-8 or a NUL is refused in both sources, not raised on" do
    for source <- [:body, :query], value <- [<<194, 169, 255, 254>>, "a" <> <<0>>] do
      assert fetch(%{"k" => value}, :string, source: source, max: 10) == {:error, :bad}
    end
  end

  describe "body values keep their JSON type" do
    test "booleans" do
      assert fetch(%{"k" => true}, :boolean) == {:ok, true}
      assert fetch(%{"k" => false}, :boolean) == {:ok, false}

      for bad <- ["true", "1", 1, 0, "false"],
          do: assert(fetch(%{"k" => bad}, :boolean) == {:error, :bad})
    end

    test "integers" do
      assert fetch(%{"k" => 3}, :integer) == {:ok, 3}
      assert fetch(%{"k" => 9_007_199_254_740_991}, :integer) == {:ok, 9_007_199_254_740_991}
      assert fetch(%{"k" => 9_007_199_254_740_992}, :integer) == {:error, :bad}

      for bad <- ["3", 3.0, 1.5, true],
          do: assert(fetch(%{"k" => bad}, :integer) == {:error, :bad})

      assert fetch(%{"k" => 1}, :pos_integer) == {:ok, 1}
      assert fetch(%{"k" => 0}, :pos_integer) == {:error, :bad}
    end

    test "uuids are lowercase and hyphenated" do
      assert fetch(%{"k" => @uuid}, :uuid) == {:ok, @uuid}
      assert fetch(%{"k" => String.upcase(@uuid)}, :uuid) == {:error, :bad}
      assert fetch(%{"k" => String.replace(@uuid, "-", "")}, :uuid) == {:error, :bad}
      assert fetch(%{"k" => 5}, :uuid) == {:error, :bad}
    end

    test "strings, maps, enums and uuid lists" do
      assert fetch(%{"k" => "abc"}, :string, min: 1, max: 3) == {:ok, "abc"}
      assert fetch(%{"k" => ""}, :string, min: 1) == {:error, :bad}
      assert fetch(%{"k" => "abcd"}, :string, max: 3) == {:error, :bad}
      assert fetch(%{"k" => %{"a" => 1}}, :map) == {:ok, %{"a" => 1}}
      assert fetch(%{"k" => []}, :map) == {:error, :bad}
      assert fetch(%{"k" => "a"}, {:enum, ["a", "b"]}) == {:ok, "a"}
      assert fetch(%{"k" => "c"}, {:enum, ["a", "b"]}) == {:error, :bad}
      assert fetch(%{"k" => [@uuid, @uuid]}, {:uuid_list, 2}) == {:ok, [@uuid]}
      assert fetch(%{"k" => []}, {:uuid_list, 2}) == {:error, :bad}
      assert fetch(%{"k" => [@uuid, "x"]}, {:uuid_list, 2}) == {:error, :bad}
    end

    test "distinct uuids keep order, allow an empty list and refuse duplicates" do
      other = "22222222-2222-4222-8222-222222222222"

      assert fetch(%{"k" => [other, @uuid]}, {:distinct_uuids, 2}) == {:ok, [other, @uuid]}
      assert fetch(%{"k" => []}, {:distinct_uuids, 2}) == {:ok, []}
      assert fetch(%{"k" => [@uuid, @uuid]}, {:distinct_uuids, 2}) == {:error, :bad}
      assert fetch(%{"k" => [@uuid, "x"]}, {:distinct_uuids, 2}) == {:error, :bad}
      assert fetch(%{"k" => @uuid}, {:distinct_uuids, 2}) == {:error, :bad}
      assert fetch(%{"k" => [@uuid, other, @uuid]}, {:distinct_uuids, 2}) == {:error, :bad}

      assert fetch(%{"k" => [@uuid, other, @uuid]}, {:distinct_uuids, 2}, too_many_reason: :many) ==
               {:error, :many}
    end
  end

  describe "query values are parsed strings" do
    defp query(value, type, opts \\ []),
      do: fetch(%{"k" => value}, type, [source: :query] ++ opts)

    test "booleans accept only true and false" do
      assert query("true", :boolean) == {:ok, true}
      assert query("false", :boolean) == {:ok, false}

      for bad <- ["1", "TRUE", "maybe", "", ["true"], %{"a" => "b"}],
          do: assert(query(bad, :boolean) == {:error, :bad})
    end

    test "integers are digits" do
      assert query("25", :integer) == {:ok, 25}
      assert query("-3", :integer) == {:ok, -3}
      assert query("1", :pos_integer) == {:ok, 1}

      for bad <- ["0", "1.5", "1e3", " 1", "", "abc", "99999999999999999", ["1"]] do
        assert query(bad, :pos_integer) == {:error, :bad}
      end
    end

    test "uuid lists are comma-separated" do
      other = Ecto.UUID.generate()
      assert query("#{@uuid},#{other},#{@uuid}", {:uuid_list, 3}) == {:ok, [@uuid, other]}
      assert query("", {:uuid_list, 3}) == {:error, :bad}
      assert query("#{@uuid},", {:uuid_list, 3}) == {:error, :bad}
      assert query("#{@uuid},#{other}", {:uuid_list, 1}) == {:error, :bad}
      assert query([@uuid], {:uuid_list, 3}) == {:error, :bad}
    end

    test "a map is a body type only" do
      assert query("x", :map) == {:error, :bad}
    end
  end

  test "non-negative integers accept zero and refuse negatives in both sources" do
    assert fetch(%{"k" => 0}, :non_neg_integer) == {:ok, 0}
    assert fetch(%{"k" => -1}, :non_neg_integer) == {:error, :bad}
    assert fetch(%{"k" => "0"}, :non_neg_integer, source: :query) == {:ok, 0}
    assert fetch(%{"k" => "-1"}, :non_neg_integer, source: :query) == {:error, :bad}
    assert fetch(%{"k" => "1.0"}, :non_neg_integer, source: :query) == {:error, :bad}
  end

  test "limit parses an integer and clamps it, defaulting when absent" do
    assert Params.limit(%{}, 50, 100) == {:ok, 50}
    assert Params.limit(%{"limit" => "7"}, 50, 100) == {:ok, 7}
    assert Params.limit(%{"limit" => "0"}, 50, 100) == {:ok, 1}
    assert Params.limit(%{"limit" => "-3"}, 50, 100) == {:ok, 1}
    assert Params.limit(%{"limit" => "500"}, 50, 100) == {:ok, 100}

    for bad <- ["", "x", "1.5", ["1"]],
        do: assert(Params.limit(%{"limit" => bad}, 50, 100) == {:error, :invalid_limit})
  end
end
