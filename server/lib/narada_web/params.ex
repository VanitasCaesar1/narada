defmodule NaradaWeb.Params do
  @moduledoc """
  Strict parsing of request parameters, shared by controllers and channels.

  Ecto casting is not used: `Ecto.Type.cast(:boolean, "1")` and `Ecto.Type.cast(:integer, "3")`
  succeed, and a client API must not accept them. Body values must already have their JSON
  type; `null` is refused. Query values are strings and are parsed (`"true"`, `"false"`,
  digits, comma-separated ids).

  Controllers pass `Map.merge(conn.body_params, conn.path_params)` for body fields and
  `conn.query_params` for query fields. `conn.params` is not used.

  ## Types

    * `:uuid`: a lowercase UUID string, see `uuid?/1`
    * `:boolean`
    * `:integer`: a JSON integer, or digits (optionally signed) in a query, within 2^53 - 1
    * `:pos_integer`: an integer of at least 1
    * `:non_neg_integer`: an integer of at least 0
    * `:string`: valid UTF-8 without a NUL character (PostgreSQL cannot store one); `min:` and
      `max:` bound its length in characters
    * `:map`: a JSON object (body only) with no NUL character in any key or string
    * `{:enum, values}`: one of the strings in `values`
    * `{:uuid_list, max}`: 1 to `max` UUIDs, duplicates removed, as a list in a body or as a
      comma-separated string in a query
    * `{:distinct_uuids, max}`: 0 to `max` UUIDs, a list in a body only, duplicates refused.
      A list longer than `max` gives the reason `:too_many` in place of the `reason:` option.

  ## Options

    * `reason:` the reason atom of the error (required)
    * `required:` an absent key is an error when `true` (default `false`)
    * `default:` the value of an absent key (default `nil`)
    * `source:` `:body` (default) or `:query`
    * `too_many_reason:` the reason for a `{:distinct_uuids, max}` list over `max` (default
      `reason:`)
  """

  @max_integer 9_007_199_254_740_991
  @uuid_regex ~r/\A[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  @digits ~r/\A-?[0-9]{1,16}\z/

  @type type ::
          :uuid
          | :boolean
          | :integer
          | :pos_integer
          | :non_neg_integer
          | :string
          | :map
          | {:enum, [String.t()]}
          | {:uuid_list, pos_integer()}
          | {:distinct_uuids, pos_integer()}

  @doc "True for a lowercase, hyphenated UUID string. Upper-case input is refused."
  @spec uuid?(term()) :: boolean()
  def uuid?(value) when is_binary(value), do: Regex.match?(@uuid_regex, value)
  def uuid?(_value), do: false

  @doc """
  True when no string in `term` (a key or a value, at any depth) holds a NUL character.
  PostgreSQL refuses `\\u0000` in `text` and `jsonb`, so a request that carries one is refused
  before it reaches the database.
  """
  @spec nul_free?(term()) :: boolean()
  def nul_free?(value) when is_binary(value), do: :binary.match(value, <<0>>) == :nomatch
  def nul_free?(value) when is_list(value), do: Enum.all?(value, &nul_free?/1)

  def nul_free?(value) when is_map(value),
    do: Enum.all?(value, fn {key, val} -> nul_free?(key) and nul_free?(val) end)

  def nul_free?(_value), do: true

  @doc "Reads `key` from `params` as `type`: `{:ok, value}` or `{:error, reason}`."
  @spec fetch(map(), String.t(), type(), keyword()) :: {:ok, term()} | {:error, atom()}
  def fetch(params, key, type, opts) when is_map(params) do
    reason = Keyword.fetch!(opts, :reason)
    source = Keyword.get(opts, :source, :body)

    case Map.fetch(params, key) do
      :error ->
        if Keyword.get(opts, :required, false),
          do: {:error, reason},
          else: {:ok, Keyword.get(opts, :default)}

      {:ok, value} ->
        case parse(source, type, value, opts) do
          {:ok, _} = ok -> ok
          :too_many -> {:error, Keyword.get(opts, :too_many_reason, reason)}
          :error -> {:error, reason}
        end
    end
  end

  @doc """
  Reads the query parameter `limit` as an integer and clamps it to `1..max`; an absent one is
  `default`. Anything that is not an integer is `{:error, :invalid_limit}`.
  """
  @spec limit(map(), pos_integer(), pos_integer()) :: {:ok, pos_integer()} | {:error, atom()}
  def limit(query, default, max) when is_map(query) do
    with {:ok, value} <-
           fetch(query, "limit", :integer,
             source: :query,
             default: default,
             reason: :invalid_limit
           ) do
      {:ok, value |> max(1) |> min(max)}
    end
  end

  # Body values must already have their JSON type.
  defp parse(:body, :uuid, value, _opts), do: if(uuid?(value), do: {:ok, value}, else: :error)
  defp parse(:body, :boolean, value, _opts) when is_boolean(value), do: {:ok, value}
  defp parse(:body, :integer, value, _opts), do: integer(value, -@max_integer..@max_integer)
  defp parse(:body, :pos_integer, value, _opts), do: integer(value, 1..@max_integer)
  defp parse(:body, :non_neg_integer, value, _opts), do: integer(value, 0..@max_integer)

  defp parse(:body, :map, value, _opts) when is_map(value),
    do: if(nul_free?(value), do: {:ok, value}, else: :error)

  defp parse(:body, {:uuid_list, max}, value, _opts) when is_list(value),
    do: uuid_list(value, max)

  defp parse(:body, {:distinct_uuids, max}, value, _opts) when is_list(value),
    do: distinct_uuids(value, max)

  # Query values are strings.
  defp parse(:query, :uuid, value, opts), do: parse(:body, :uuid, value, opts)
  defp parse(:query, :boolean, "true", _opts), do: {:ok, true}
  defp parse(:query, :boolean, "false", _opts), do: {:ok, false}

  defp parse(:query, type, value, _opts)
       when type in [:integer, :pos_integer, :non_neg_integer] and is_binary(value) do
    min =
      case type do
        :integer -> -@max_integer
        :non_neg_integer -> 0
        :pos_integer -> 1
      end

    if Regex.match?(@digits, value),
      do: integer(String.to_integer(value), min..@max_integer),
      else: :error
  end

  defp parse(:query, {:uuid_list, max}, value, _opts) when is_binary(value),
    do: value |> String.split(",") |> uuid_list(max)

  # Shared by both sources.
  # Invalid UTF-8 is refused before `String.length/1`, which can raise on it.
  defp parse(_source, :string, value, opts) when is_binary(value) do
    with true <- String.valid?(value) and nul_free?(value),
         length = String.length(value),
         true <- length >= Keyword.get(opts, :min, 0),
         true <- length <= Keyword.get(opts, :max, :infinity) do
      {:ok, value}
    else
      false -> :error
    end
  end

  defp parse(_source, {:enum, values}, value, _opts) when is_binary(value),
    do: if(value in values, do: {:ok, value}, else: :error)

  defp parse(_source, _type, _value, _opts), do: :error

  defp integer(value, range) when is_integer(value),
    do: if(value in range, do: {:ok, value}, else: :error)

  defp integer(_value, _range), do: :error

  defp distinct_uuids(values, max) do
    cond do
      length(values) > max -> :too_many
      Enum.all?(values, &uuid?/1) and values == Enum.uniq(values) -> {:ok, values}
      true -> :error
    end
  end

  defp uuid_list(values, max) do
    if values != [] and length(values) <= max and Enum.all?(values, &uuid?/1),
      do: {:ok, Enum.uniq(values)},
      else: :error
  end
end
