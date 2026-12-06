defmodule NaradaWeb.RateLimitCoverageTest do
  @moduledoc """
  Every client route and socket event has a rate limit class. A new route or event fails here
  until it is added to `NaradaWeb.RateLimitClasses` or its channel's `event_classes/0`.
  """
  use ExUnit.Case, async: true

  alias NaradaWeb.{PresenceChannel, Realtime, RateLimitClasses, RoomChannel}

  @classes Narada.Limits.rate_limit_actions()

  defp client_routes do
    for %{path: "/api/v1" <> _ = path, plug: controller, plug_opts: action, verb: verb} <-
          Phoenix.Router.routes(NaradaWeb.Router),
        do: {verb, path, controller, action}
  end

  test "every /api/v1 route has a class" do
    routes = client_routes()
    assert length(routes) == 28

    missing =
      for {verb, path, controller, action} <- routes,
          RateLimitClasses.for(controller, action) == nil,
          do: "#{verb} #{path} (#{inspect(controller)}.#{action})"

    assert missing == [], "routes without a rate limit class: #{inspect(missing)}"
  end

  test "every class in the map is a configurable class and names a real route" do
    actions = for {_verb, _path, controller, action} <- client_routes(), do: {controller, action}

    for {key, class} <- RateLimitClasses.all() do
      assert class in @classes
      assert key in actions, "#{inspect(key)} is not an /api/v1 route"
    end
  end

  test "every class has at least one route or event" do
    used =
      Enum.uniq(
        Map.values(RateLimitClasses.all()) ++
          Map.values(RoomChannel.event_classes()) ++
          Map.values(PresenceChannel.event_classes())
      )

    assert Enum.sort(used) == Enum.sort(@classes)
  end

  test "no /admin/v1 route is limited" do
    for %{path: "/admin/v1" <> _, plug: controller, plug_opts: action} <-
          Phoenix.Router.routes(NaradaWeb.Router),
        do: assert(RateLimitClasses.for(controller, action) == nil)
  end

  test "the channels together classify every client socket event" do
    classified =
      Map.keys(RoomChannel.event_classes()) ++ Map.keys(PresenceChannel.event_classes())

    assert Enum.sort(classified) == Enum.sort(Enum.concat(Map.values(Realtime.client_events())))

    for {_event, class} <-
          Map.merge(RoomChannel.event_classes(), PresenceChannel.event_classes()),
        do: assert(class in @classes)
  end

  test "each channel classifies exactly the events it handles" do
    assert Map.keys(RoomChannel.event_classes()) |> Enum.sort() ==
             Enum.sort(Realtime.client_events()["room"])

    assert Map.keys(PresenceChannel.event_classes()) |> Enum.sort() ==
             Enum.sort(Realtime.client_events()["presence"])
  end
end
