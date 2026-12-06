defmodule NaradaWeb.RealtimeDocTest do
  @moduledoc """
  `docs/protocol/realtime.md` lists exactly the events and room event types the server has, and
  names payload schemas that exist in `docs/openapi.yaml`.
  """
  use ExUnit.Case, async: true

  alias Narada.Ledger.EventType
  alias NaradaWeb.Realtime

  @doc_path Path.expand("../../../docs/protocol/realtime.md", __DIR__)
  @spec_path Path.expand("../../../docs/openapi.yaml", __DIR__)
  @external_resource @doc_path
  @external_resource @spec_path

  setup_all do
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)
    %{schemas: YamlElixir.read_from_file!(@spec_path)["components"]["schemas"]}
  end

  # The body of the `## <name>` section.
  defp section(name) do
    [_, rest] = @doc_path |> File.read!() |> String.split("\n## #{name}\n", parts: 2)
    rest |> String.split("\n## ", parts: 2) |> hd()
  end

  # The cells of every table row whose first cell is a single backticked word.
  defp rows(name) do
    for line <- String.split(section(name), "\n"),
        String.starts_with?(line, "| `"),
        cells = line |> String.trim() |> String.trim("|") |> String.split(~r/(?<!\\)\|/),
        cells = Enum.map(cells, &String.trim/1),
        hd(cells) =~ ~r/\A`[A-Za-z0-9_.:]+`\z/ do
      cells
    end
  end

  defp unquote_cell(cell), do: String.trim(cell, "`")

  # The first backticked word of a cell, or nil.
  defp first_word(cell) do
    case Regex.run(~r/`([A-Za-z][A-Za-z0-9_]*)`/, cell) do
      [_, word] -> word
      nil -> nil
    end
  end

  # The required fields of a schema, following `$ref` and `allOf`.
  defp required(schemas, %{"$ref" => "#/components/schemas/" <> name}),
    do: required(schemas, schemas[name])

  defp required(schemas, %{"allOf" => parts} = schema),
    do: Enum.flat_map(parts, &required(schemas, &1)) ++ Map.get(schema, "required", [])

  defp required(_schemas, schema), do: Map.get(schema, "required", [])

  test "the server events table is Realtime.server_events/0" do
    documented = for [event | _] <- rows("Server events"), do: unquote_cell(event)
    assert Enum.sort(documented) == Enum.sort(Realtime.server_events())
  end

  test "the client events table is Realtime.client_events/0" do
    documented =
      for [event, topic | _] <- rows("Client events") do
        [kind | _] = topic |> unquote_cell() |> String.split(":")
        {kind, unquote_cell(event)}
      end

    expected =
      for {kind, events} <- Realtime.client_events(), event <- events, do: {kind, event}

    assert Enum.sort(documented) == Enum.sort(expected)
  end

  test "the payload and reply schemas the tables name exist", %{schemas: schemas} do
    for table <- ["Server events", "Client events"],
        [event, _topic, payload | rest] <- rows(table),
        cell <- [payload | rest],
        name = first_word(cell),
        name =~ ~r/\A[A-Z]/ do
      assert is_map_key(schemas, name), "#{table}: #{unquote_cell(event)} names unknown #{name}"
    end
  end

  test "the room event types table lists EventType.all/0 with each payload's fields", %{
    schemas: schemas
  } do
    rows = rows("Room event types")

    assert rows |> Enum.map(fn [type | _] -> unquote_cell(type) end) |> Enum.sort() ==
             Enum.sort(EventType.all())

    for [type, schema, fields] <- rows do
      name = first_word(schema)
      assert is_map_key(schemas, name), "#{unquote_cell(type)} names unknown #{name}"

      documented = Regex.scan(~r/`([a-z_]+)`/, fields) |> Enum.map(&List.last/1) |> Enum.sort()

      assert documented == schemas |> required(schemas[name]) |> Enum.uniq() |> Enum.sort(),
             "#{unquote_cell(type)}: the fields differ from #{name}"
    end
  end

  test "the RoomEvent schema lists EventType.all/0", %{schemas: schemas} do
    [%{"enum" => types} | _] = schemas["RoomEvent"]["properties"]["type"]["anyOf"]
    assert Enum.sort(types) == Enum.sort(EventType.all())
  end
end
