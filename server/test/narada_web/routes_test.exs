defmodule NaradaWeb.RoutesTest do
  use ExUnit.Case, async: true

  test "the route table has only /api/v1, /admin/v1, /health and /dev" do
    paths = NaradaWeb.Router.__routes__() |> Enum.map(& &1.path) |> Enum.uniq()

    for path <- paths do
      assert String.starts_with?(path, ["/api/v1/", "/admin/v1/", "/dev"]) or path == "/health",
             "unexpected route #{path}"
    end

    assert Enum.any?(paths, &String.starts_with?(&1, "/api/v1/"))
  end

  test "the moved routes exist and the old ones are gone" do
    routes = for r <- NaradaWeb.Router.__routes__(), do: {r.verb, r.path}

    for route <- [
          {:get, "/api/v1/inbox"},
          {:get, "/api/v1/rooms/:room_id"},
          {:patch, "/api/v1/rooms/:room_id/me"},
          {:post, "/api/v1/rooms/:room_id/hide"},
          {:post, "/api/v1/rooms/:room_id/read"},
          {:delete, "/api/v1/rooms/:room_id/members/:user_id"},
          {:post, "/api/v1/messages/:message_id/reports"},
          {:get, "/api/v1/users"}
        ] do
      assert route in routes, "missing #{inspect(route)}"
    end

    for route <- [
          {:get, "/api/v1/inbox/archived"},
          {:patch, "/api/v1/rooms/:room_id/mute"},
          {:delete, "/api/v1/rooms/:room_id"}
        ] do
      refute route in routes, "still routed: #{inspect(route)}"
    end
  end
end
