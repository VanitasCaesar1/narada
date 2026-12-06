defmodule NaradaWeb.OpenApiCoverageTest do
  @moduledoc """
  The two OpenAPI files describe exactly the routes the router serves, with usable operation
  ids, resolvable references and error codes that exist in the catalog with the status they
  are listed under.
  """
  use ExUnit.Case, async: true

  alias NaradaWeb.ErrorCodes

  @methods ~w(get put post patch delete)
  @specs [
    client: {"openapi.yaml", "/api/v1"},
    admin: {"openapi-admin.yaml", "/admin/v1"}
  ]

  setup_all do
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)

    specs =
      for {name, {file, prefix}} <- @specs, into: %{} do
        document = YamlElixir.read_from_file!(Path.expand("../../../docs/#{file}", __DIR__))
        {name, %{document: document, prefix: prefix, file: file}}
      end

    %{specs: specs}
  end

  defp operations(%{document: document, prefix: prefix}) do
    for {path, item} <- document["paths"],
        {method, operation} <- item,
        method in @methods do
      {method, prefix <> path, operation}
    end
  end

  defp all_operations(specs),
    do:
      Enum.flat_map(specs, fn {name, spec} ->
        Enum.map(operations(spec), &Tuple.insert_at(&1, 3, name))
      end)

  defp router_pairs do
    for %{verb: verb, path: path} <- Phoenix.Router.routes(NaradaWeb.Router),
        verb != :head,
        String.starts_with?(path, ["/api/v1/", "/admin/v1/"]) do
      {Atom.to_string(verb), Regex.replace(~r/:([a-z_]+)/, path, "{\\1}")}
    end
  end

  test "every /api/v1 and /admin/v1 route is documented, and every operation has a route", %{
    specs: specs
  } do
    documented =
      for {method, path, _operation, _name} <- all_operations(specs), do: {method, path}

    routed = router_pairs()

    assert Enum.sort(documented) == Enum.sort(routed),
           "only documented: #{inspect(documented -- routed)}; only routed: #{inspect(routed -- documented)}"
  end

  test "an operation id is present, camelCase and unique across both specs", %{specs: specs} do
    ids =
      for {method, path, operation, _name} <- all_operations(specs) do
        id = operation["operationId"]
        assert is_binary(id), "#{method} #{path} has no operationId"
        assert id =~ ~r/\A[a-z][A-Za-z0-9]*\z/, "#{id} is not camelCase"
        id
      end

    assert ids -- Enum.uniq(ids) == [], "duplicate operationId: #{inspect(ids -- Enum.uniq(ids))}"
  end

  test "an operation has a summary, one declared tag and a success response", %{specs: specs} do
    for {name, %{document: document} = spec} <- specs,
        {method, path, operation} <- operations(spec) do
      where = "#{name} #{method} #{path}"
      declared = Enum.map(document["tags"], & &1["name"])

      assert is_binary(operation["summary"]) and operation["summary"] != "",
             "#{where}: no summary"

      assert [tag] = operation["tags"], "#{where}: needs exactly one tag"
      assert tag in declared, "#{where}: tag #{tag} is not declared"

      assert Enum.any?(Map.keys(operation["responses"]), &String.starts_with?(&1, "2")),
             "#{where}: no 2xx response"
    end
  end

  test "both specs declare the bearer scheme, the root server and a default security", %{
    specs: specs
  } do
    for {name, %{document: document}} <- specs do
      assert %{"type" => "http", "scheme" => "bearer"} =
               document["components"]["securitySchemes"]["bearerAuth"],
             "#{name}: no bearerAuth scheme"

      assert document["security"] == [%{"bearerAuth" => []}]
      assert document["servers"] == [%{"url" => "/"}]
      assert document["openapi"] == "3.1.0"
    end
  end

  test "every path parameter of a path is declared", %{specs: specs} do
    for {name, %{document: document} = spec} <- specs,
        {method, path, operation} <- operations(spec) do
      declared =
        for parameter <- operation["parameters"] || [],
            resolved = resolve(document, parameter),
            resolved["in"] == "path",
            do: resolved["name"]

      template = String.replace_prefix(path, spec.prefix, "")
      used = for [_, param] <- Regex.scan(~r/\{(\w+)\}/, template), do: param

      assert Enum.sort(declared) == Enum.sort(used),
             "#{name} #{method} #{path}: declares #{inspect(declared)}, path uses #{inspect(used)}"
    end
  end

  test "every $ref resolves inside its file", %{specs: specs} do
    for {name, %{document: document}} <- specs, ref <- refs(document) do
      assert resolve_ref(document, ref) != nil, "#{name}: #{ref} does not resolve"
    end
  end

  test "an error response names the codes it can return, with the status they have", %{
    specs: specs
  } do
    admin_only = Enum.map(ErrorCodes.admin_reasons(), &Atom.to_string/1)
    catalog = Map.new(ErrorCodes.codes(), &{Atom.to_string(&1), &1})

    for {name, spec} <- specs, {method, path, operation} <- operations(spec) do
      for {status, response} <- operation["responses"], String.to_integer(status) >= 400 do
        where = "#{name} #{method} #{path} #{status}"

        assert response["content"]["application/json"]["schema"] ==
                 %{"$ref" => "#/components/schemas/ErrorResponse"},
               "#{where}: the body is not an ErrorResponse"

        codes = Regex.scan(~r/`([a-z_]+)`/, response["description"]) |> Enum.map(&List.last/1)
        assert codes != [], "#{where}: lists no codes"

        for code <- codes do
          assert is_map_key(catalog, code), "#{where}: #{code} is not in the catalog"

          assert ErrorCodes.status(catalog[code]) == String.to_integer(status),
                 "#{where}: #{code} has status #{ErrorCodes.status(catalog[code])}"

          if name == :client,
            do: refute(code in admin_only, "#{where}: #{code} is an admin-only code")
        end
      end
    end
  end

  test "every operation can answer 401, and operations with a body can answer 413 and 415",
       %{specs: specs} do
    for {name, spec} <- specs, {method, path, operation} <- operations(spec) do
      statuses = Map.keys(operation["responses"])
      assert "401" in statuses, "#{name} #{method} #{path}: no 401"

      if operation["requestBody"] do
        for status <- ~w(413 415),
            do: assert(status in statuses, "#{name} #{method} #{path}: no #{status}")
      end
    end
  end

  defp resolve(document, %{"$ref" => ref}), do: resolve_ref(document, ref)
  defp resolve(_document, value), do: value

  defp resolve_ref(document, "#/" <> pointer) do
    pointer |> String.split("/") |> Enum.reduce(document, fn key, acc -> acc && acc[key] end)
  end

  defp refs(%{} = map) do
    Enum.flat_map(map, fn
      {"$ref", "#/" <> _ = ref} -> [ref]
      {_key, value} -> refs(value)
    end)
  end

  defp refs(list) when is_list(list), do: Enum.flat_map(list, &refs/1)
  defp refs(_other), do: []
end
