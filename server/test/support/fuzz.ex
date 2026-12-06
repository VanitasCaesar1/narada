defmodule Narada.Fuzz do
  @moduledoc """
  Shared pieces of the `:fuzz` property tests in `test/fuzz`.

  `FUZZ_RUNS` sets the runs of each property (default 100) and `FUZZ_SEED` the seed (read in
  `test/test_helper.exs`). The generators build what a client could send: JSON-like values of
  any type and depth, huge numbers and strings, and binaries that are not valid UTF-8.
  `catalogued?/2` is the oracle: an error reason must map to a code of
  `docs/protocol/errors.json`, and `internal` is not one a parser may return.
  """

  import StreamData

  alias NaradaWeb.ErrorCodes

  @errors_json Path.expand("../../../docs/protocol/errors.json", __DIR__)
  @external_resource @errors_json
  @codes @errors_json |> File.read!() |> Jason.decode!() |> Enum.map(& &1["code"])

  @doc "The runs of one property: `FUZZ_RUNS`, default 100."
  @spec runs() :: pos_integer()
  def runs, do: "FUZZ_RUNS" |> System.get_env("100") |> String.to_integer()

  @doc "The codes of `docs/protocol/errors.json`."
  @spec codes() :: [String.t()]
  def codes, do: @codes

  @doc """
  True when `reason` maps to a catalogued code other than `internal`. `scope` is `:client` or
  `:admin`, the two `ErrorCodes.from_reason` entry points.
  """
  @spec catalogued?(term(), :client | :admin) :: boolean()
  def catalogued?(reason, scope \\ :client) do
    {code, _details} =
      case scope do
        :client -> ErrorCodes.from_reason(reason)
        :admin -> ErrorCodes.from_reason(reason, :admin)
      end

    code != :internal and Atom.to_string(code) in @codes
  end

  @doc "A binary that is usually not valid UTF-8."
  def invalid_utf8 do
    bind(binary(min_length: 1, max_length: 24), fn bytes ->
      constant(bytes <> <<0xFF, 0xFE>>)
    end)
  end

  @doc """
  A string, a binary that is not UTF-8, a UUID or an odd one (empty, NUL, emoji, combining).

  `valid: true` leaves out the binaries that are not UTF-8. A JSON body, a query string and a
  socket frame are decoded before a parser sees them, and the decoder refuses invalid UTF-8, so
  the tests that go through a controller use it. The parsers called directly take both.
  """
  def text(opts \\ []) do
    invalid = if opts[:valid], do: [], else: [{2, invalid_utf8()}]

    frequency(
      invalid ++
        [
          {6, string(:printable, max_length: 40)},
          {2, string(:ascii, max_length: 300)},
          {2, uuid()},
          {2, member_of(["", " ", "\0", "\u202E", "\u{1F600}", "e\u0301", "true", "null", "-1"])}
        ]
    )
  end

  @doc "A lowercase UUID string, now and then with a wrong case or a wrong length."
  def uuid do
    frequency([
      {5, valid_uuid()},
      {1, map(valid_uuid(), &String.upcase/1)},
      {1, map(valid_uuid(), &binary_part(&1, 0, 35))}
    ])
  end

  @doc "A well-formed lowercase UUID string (from the property's own seed)."
  def valid_uuid do
    map(binary(length: 16), fn bytes ->
      {:ok, uuid} = Ecto.UUID.load(bytes)
      uuid
    end)
  end

  @doc "A JSON number or an integer far beyond 2^53."
  def number do
    one_of([
      integer(),
      integer(-10..10),
      member_of([9_007_199_254_740_991, 9_007_199_254_740_992, -9_007_199_254_740_991]),
      map(integer(20..400), &Integer.pow(10, &1)),
      map(integer(), &(&1 / 7)),
      member_of([0.0, -0.0, 1.0e308, 1.5e-300])
    ])
  end

  @doc "Any scalar a JSON body can hold, plus invalid UTF-8."
  def scalar(opts \\ []), do: one_of([constant(nil), boolean(), number(), text(opts)])

  @doc "A JSON-like value: scalars, and lists and objects nested up to a few levels."
  def json_value(opts \\ []) do
    tree(scalar(opts), fn child ->
      one_of([
        list_of(child, max_length: 6),
        map_of(text(opts), child, max_length: 6)
      ])
    end)
  end

  @doc "A list or an object nested `depth` levels deep, for stack and recursion limits."
  def deep_value do
    bind(integer(50..500), fn depth ->
      constant(Enum.reduce(1..depth, "x", fn _, acc -> %{"k" => [acc]} end))
    end)
  end

  @doc "A very long string, up to about 600 KB."
  def huge_text do
    bind(integer(1..4), fn n -> constant(String.duplicate("a\u00e9", n * 100_000)) end)
  end

  @doc "A value of any type: usually `json_value/0`, now and then a very deep or a huge one."
  def any_value(opts \\ []),
    do: frequency([{38, json_value(opts)}, {1, deep_value()}, {1, huge_text()}])

  @doc """
  A request map for `fields`, a list of `{key, valid_value_generator}`. Each key is absent,
  holds a valid value or holds any value; extra keys and an empty map also appear.
  """
  def params(fields, opts \\ []) do
    entries =
      Enum.map(fields, fn {key, valid} ->
        one_of([
          constant(:absent),
          map(valid, &{key, &1}),
          map(any_value(opts), &{key, &1})
        ])
      end)

    extra = list_of({text(opts), any_value(opts)}, max_length: 3)

    map({fixed_list(entries), extra}, fn {present, extra} ->
      present |> Enum.reject(&(&1 == :absent)) |> Kernel.++(extra) |> Map.new()
    end)
  end

  @doc "Like `params/1`, over any value in place of a map now and then."
  def params_or_garbage(fields),
    do: frequency([{9, params(fields)}, {1, any_value()}])
end
