defmodule NaradaWeb.SpecAssertions do
  @moduledoc """
  Assertions against the named schemas in `components/schemas` of `docs/openapi.yaml`.

  The spec is loaded once, built with JSV (`JSV.build_init!(formats: [...])`, the default
  formats plus `int64`, which JSV does not know), and one validator
  key is built per component. The built root is kept in `:persistent_term`. JSV validates a
  component of a document that is not itself a schema through `key:`, so Phoenix event
  payloads, join replies and channel replies are checked against the same schemas as HTTP
  bodies, with no operation needed.

  Values are checked in their wire form: atoms and structs go through Jason first.
  """

  import ExUnit.Assertions

  defmodule Int64Format do
    @moduledoc false
    # JSV rejects a format it does not know when formats are on. OpenAPI uses `int64` for
    # integers, and a JSON Schema validator has no format for it.
    @behaviour JSV.FormatValidator

    @impl true
    def supported_formats, do: ["int64"]

    @impl true
    def applies_to_type?("int64", data), do: is_integer(data)

    @impl true
    def validate_cast("int64", data)
        when data in -9_223_372_036_854_775_808..9_223_372_036_854_775_807,
        do: {:ok, data}

    def validate_cast("int64", _data), do: {:error, "not an int64"}
  end

  @spec_paths [
    Path.expand("../../../docs/openapi.yaml", __DIR__),
    Path.expand("../../../docs/openapi-admin.yaml", __DIR__)
  ]
  for path <- @spec_paths, do: @external_resource(path)
  @timestamp ~r/\A\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}\.\d{6}Z\z/

  @doc "The names of every schema in `components/schemas` of either file (a name in both is listed once)."
  @spec component_names() :: [String.t()]
  def component_names,
    do: specs() |> Enum.flat_map(&Map.keys(&1.keys)) |> Enum.uniq() |> Enum.sort()

  @doc "Validates `value` against the component `name` and returns its wire form."
  @spec assert_schema(term(), String.t()) :: term()
  def assert_schema(value, name) do
    wire = wire(value)

    case check_schema(wire, name) do
      :ok ->
        wire

      {:error, error} ->
        flunk(
          "#{name} schema rejected the value:\n#{inspect(JSV.normalize_error(error), pretty: true)}\n" <>
            "value:\n#{inspect(wire, pretty: true)}"
        )
    end
  end

  @doc "Validates `value` against the component `name`: `:ok`, or `{:error, error}` without failing the test."
  @spec check_schema(term(), String.t()) :: :ok | {:error, JSV.ValidationError.t()}
  def check_schema(value, name) do
    {root, key} =
      Enum.find_value(specs(), fn %{root: root, keys: keys} ->
        if key = Map.get(keys, name), do: {root, key}
      end) || flunk("no component schema named #{inspect(name)}")

    case JSV.validate(wire(value), root, key: key) do
      {:ok, _} -> :ok
      {:error, error} -> {:error, error}
    end
  end

  @doc """
  Asserts the response status and validates the body against the component `name`: the
  `data` member, or the `error` member for `"Error"`. Returns the validated member.
  """
  @spec assert_response(Plug.Conn.t(), integer(), String.t()) :: term()
  def assert_response(conn, status, name) do
    body = Phoenix.ConnTest.json_response(conn, status)
    member = if name == "Error", do: "error", else: "data"
    assert Map.has_key?(body, member), "response body has no #{inspect(member)}: #{inspect(body)}"
    assert_schema(body[member], name)
  end

  @doc """
  Asserts that a wire value has no `inserted_at` key anywhere and that every `*_at` and
  `expires_at` string is an RFC 3339 UTC timestamp with six fractional digits and `Z`. Pass
  `except: ["payload"]` to leave the stored payloads of room events out.
  """
  @spec assert_wire_timestamps(term(), keyword()) :: :ok
  def assert_wire_timestamps(value, opts \\ []) do
    walk(wire(value), Keyword.get(opts, :except, []))
    :ok
  end

  defp walk(map, except) when is_map(map) do
    Enum.each(map, fn {key, value} ->
      refute key == "inserted_at", "public object has an inserted_at key: #{inspect(map)}"

      cond do
        key in except ->
          :ok

        String.ends_with?(key, "_at") and is_binary(value) ->
          assert value =~ @timestamp, "#{key} is not a six-digit UTC timestamp: #{value}"

        true ->
          walk(value, except)
      end
    end)
  end

  defp walk(list, except) when is_list(list), do: Enum.each(list, &walk(&1, except))
  defp walk(_value, _except), do: :ok

  defp wire(value), do: value |> Jason.encode!() |> Jason.decode!()

  # The client spec and the admin spec, each built on its own.
  defp specs do
    case :persistent_term.get({__MODULE__, @spec_paths}, nil) do
      nil ->
        specs = Enum.map(@spec_paths, &build/1)
        :persistent_term.put({__MODULE__, @spec_paths}, specs)
        specs

      specs ->
        specs
    end
  end

  defp build(path) do
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)
    document = YamlElixir.read_from_file!(path)
    names = document |> get_in(["components", "schemas"]) |> Map.keys()

    {root_key, _normalized, ctx} =
      JSV.build_add!(
        JSV.build_init!(formats: [Int64Format | JSV.default_format_validator_modules()]),
        document
      )

    {keys, ctx} =
      Enum.reduce(names, {%{}, ctx}, fn name, {keys, ctx} ->
        ref = JSV.Ref.parse!("#/components/schemas/#{name}", :root)
        {key, ctx} = JSV.build_key!(ctx, ref)
        {Map.put(keys, name, key), ctx}
      end)

    %{root: JSV.to_root!(ctx, root_key), keys: keys}
  end
end
