defmodule NaradaWeb.FallbackController do
  @moduledoc """
  Turns `{:error, reason}` from an admin controller action into the `/admin/v1` error
  envelope. A reason is a catalog atom (see `NaradaWeb.ErrorCodes`) or an `Ecto.Changeset`,
  which becomes `validation_failed` with `details.fields`. Anything else is `internal`.
  """
  use NaradaWeb, :controller

  alias NaradaWeb.ErrorCodes
  alias NaradaWeb.ErrorJSON

  def call(conn, {:error, %Ecto.Changeset{} = changeset}) do
    respond(conn, :validation_failed, %{fields: changeset_fields(changeset)})
  end

  def call(conn, {:error, reason}) when is_atom(reason) do
    if ErrorCodes.known?(reason), do: respond(conn, reason), else: respond(conn, :internal)
  end

  def call(conn, _other), do: respond(conn, :internal)

  defp respond(conn, code, details \\ %{}) do
    conn
    |> put_status(ErrorCodes.status(code))
    |> json(ErrorJSON.envelope(code, details))
  end

  defp changeset_fields(changeset) do
    Ecto.Changeset.traverse_errors(changeset, fn {message, opts} ->
      Regex.replace(~r"%{(\w+)}", message, fn _, key ->
        opts
        |> Enum.find_value(key, fn {k, v} -> if to_string(k) == key, do: interpolate(v) end)
      end)
    end)
    |> flatten_fields()
  end

  defp interpolate(value) when is_binary(value), do: value
  defp interpolate(value) when is_atom(value) or is_number(value), do: to_string(value)
  defp interpolate(value), do: inspect(value)

  # Nested changesets give nested maps; the envelope wants field => [messages].
  defp flatten_fields(errors, prefix \\ nil) do
    Enum.reduce(errors, %{}, fn {field, value}, acc ->
      name = if prefix, do: "#{prefix}.#{field}", else: to_string(field)

      case value do
        messages when is_list(messages) and messages != [] and is_binary(hd(messages)) ->
          Map.put(acc, name, messages)

        nested when is_map(nested) ->
          Map.merge(acc, flatten_fields(nested, name))

        nested when is_list(nested) ->
          nested
          |> Enum.with_index()
          |> Enum.reduce(acc, fn {item, i}, inner ->
            Map.merge(inner, flatten_fields(%{i => item}, name))
          end)
      end
    end)
  end
end
