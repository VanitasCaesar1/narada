defmodule Narada.PolicyTest do
  use ExUnit.Case, async: false

  alias Narada.Policy

  @actions ~w(send react edit_own delete_own hide_message hide_room mute archive leave remove_member)
  @write ~w(send react edit_own delete_own hide_message)
  @non_write ~w(hide_room mute archive leave remove_member)

  setup do
    original = Application.get_env(:narada, Narada.Policy)

    on_exit(fn ->
      if original,
        do: Application.put_env(:narada, Narada.Policy, original),
        else: Application.delete_env(:narada, Narada.Policy)
    end)
  end

  defp room(attrs \\ %{}), do: Map.merge(%{kind: "group", frozen: false, send_until: nil}, attrs)

  defp member(attrs \\ %{}),
    do: Map.merge(%{role: "member", send_blocked: false, left_sequence: nil}, attrs)

  defp past, do: DateTime.add(DateTime.utc_now(), -60, :second)
  defp future, do: DateTime.add(DateTime.utc_now(), 3600, :second)

  describe "authorize/4 in order" do
    test "no member or a member who left is forbidden" do
      assert {:error, :forbidden} = Policy.authorize(room(), nil, "send")
      assert {:error, :forbidden} = Policy.authorize(room(), member(%{left_sequence: 5}), "mute")
    end

    test "forbidden comes before frozen" do
      assert {:error, :forbidden} = Policy.authorize(room(%{frozen: true}), nil, "send")
    end

    test "frozen comes before send_blocked and expired" do
      r = room(%{frozen: true, send_until: past()})
      assert {:error, :frozen} = Policy.authorize(r, member(%{send_blocked: true}), "send")
    end

    test "send_blocked comes before expired" do
      r = room(%{send_until: past()})
      assert {:error, :send_blocked} = Policy.authorize(r, member(%{send_blocked: true}), "send")
    end

    test "expired comes before the permission check" do
      r = room(%{kind: "direct", send_until: past()})
      assert {:error, :expired} = Policy.authorize(r, member(), "send")
    end

    test "send_until in the future allows writes" do
      assert :ok = Policy.authorize(room(%{send_until: future()}), member(), "send")
    end

    test "missing or false permission is not_permitted" do
      assert {:error, :not_permitted} = Policy.authorize(room(), member(), "remove_member")

      assert {:error, :not_permitted} =
               Policy.authorize(room(%{kind: "direct"}), member(), "leave")

      assert :ok = Policy.authorize(room(), member(%{role: "admin"}), "remove_member")
    end

    test "a role the profile does not list has no permissions" do
      assert {:error, :not_permitted} =
               Policy.authorize(room(%{kind: "direct"}), member(%{role: "admin"}), "send")

      assert {:error, :not_permitted} =
               Policy.authorize(room(), member(%{role: "stranger"}), "mute")
    end
  end

  describe "windows" do
    test "allowed inside the window, too_old past it" do
      assert :ok = Policy.authorize(room(), member(), "edit_own", %{age_seconds: 900})

      assert {:error, :too_old} =
               Policy.authorize(room(), member(), "edit_own", %{age_seconds: 901})

      assert :ok = Policy.authorize(room(), member(), "delete_own", %{age_seconds: 3600})

      assert {:error, :too_old} =
               Policy.authorize(room(), member(), "delete_own", %{age_seconds: 3601})
    end

    test "raises when age_seconds is missing for a window action" do
      assert_raise ArgumentError, fn -> Policy.authorize(room(), member(), "edit_own") end
      assert_raise ArgumentError, fn -> Policy.authorize(room(), member(), "delete_own", %{}) end
    end

    test "non-window actions do not need age_seconds" do
      assert :ok = Policy.authorize(room(), member(), "send")
    end
  end

  describe "locks against write and non-write actions" do
    test "frozen, send_until and send_blocked block every write action" do
      locks = [
        {room(%{frozen: true}), member(), :frozen},
        {room(%{send_until: past()}), member(), :expired},
        {room(), member(%{send_blocked: true}), :send_blocked}
      ]

      for {r, m, reason} <- locks, action <- @write do
        assert {:error, ^reason} = Policy.authorize(r, m, action, %{age_seconds: 0})
      end
    end

    test "non-write actions are not blocked by the locks" do
      locked = [
        {room(%{frozen: true}), member(%{role: "admin"})},
        {room(%{send_until: past()}), member(%{role: "admin"})},
        {room(), member(%{role: "admin", send_blocked: true})}
      ]

      for {r, m} <- locked, action <- @non_write do
        assert :ok = Policy.authorize(r, m, action)
      end
    end

    test "hide_message is blocked by frozen, expired and send_blocked; hide_room, mute, archive are not" do
      assert {:error, :frozen} = Policy.authorize(room(%{frozen: true}), member(), "hide_message")

      assert {:error, :expired} =
               Policy.authorize(room(%{send_until: past()}), member(), "hide_message")

      assert {:error, :send_blocked} =
               Policy.authorize(room(), member(%{send_blocked: true}), "hide_message")

      for action <- ~w(hide_room mute archive) do
        assert :ok = Policy.authorize(room(%{frozen: true}), member(), action)
        assert :ok = Policy.authorize(room(%{send_until: past()}), member(), action)
        assert :ok = Policy.authorize(room(), member(%{send_blocked: true}), action)
      end
    end
  end

  describe "profiles and overrides" do
    test "built-in profiles match the shipped table" do
      assert Policy.profile("direct")["member"]["leave"] == false
      assert Policy.profile("direct")["member"]["edit_own"] == 900
      assert Policy.profile("direct") |> Map.keys() == ["member"]
      assert Policy.profile("group")["admin"]["remove_member"] == true
      assert Policy.profile("group")["member"]["remove_member"] == false
      assert Policy.profile("group")["member"]["leave"] == true
      assert Policy.profile("group")["member"]["delete_own"] == 3600
    end

    test "a partial override is deep-merged and keeps every other shipped value" do
      Application.put_env(:narada, Narada.Policy,
        overrides: %{"group" => %{"member" => %{"edit_own" => 300, "react" => false}}}
      )

      group = Policy.profile("group")
      assert group["member"]["edit_own"] == 300
      assert group["member"]["react"] == false
      assert group["member"]["send"] == true
      assert group["member"]["delete_own"] == 3600
      assert group["admin"] == Policy.defaults()["group"]["admin"]
      assert Policy.profile("direct") == Policy.defaults()["direct"]

      assert {:error, :too_old} =
               Policy.authorize(room(), member(), "edit_own", %{age_seconds: 301})

      assert {:error, :not_permitted} = Policy.authorize(room(), member(), "react")
    end
  end

  describe "validate_config!/1" do
    test "accepts a valid list" do
      assert :ok = Policy.validate_config!([])
      assert :ok = Policy.validate_config!(overrides: %{})

      assert :ok =
               Policy.validate_config!(
                 overrides: %{
                   "group" => %{"member" => %{"edit_own" => 60, "send" => false}},
                   "direct" => %{"member" => %{"mute" => false}}
                 }
               )
    end

    test "raises on an unknown kind, role or action" do
      assert_raise ArgumentError, fn ->
        Policy.validate_config!(overrides: %{"channel" => %{"member" => %{"send" => true}}})
      end

      assert_raise ArgumentError, fn ->
        Policy.validate_config!(overrides: %{"group" => %{"owner" => %{"send" => true}}})
      end

      assert_raise ArgumentError, fn ->
        Policy.validate_config!(overrides: %{"group" => %{"member" => %{"kick" => true}}})
      end
    end

    test "raises on a value that is not true, false or a positive integer" do
      for bad <- ["yes", nil, 0, -5, 1.5, :on] do
        assert_raise ArgumentError, fn ->
          Policy.validate_config!(overrides: %{"group" => %{"member" => %{"edit_own" => bad}}})
        end
      end
    end

    test "raises on an integer for a non-window action" do
      assert_raise ArgumentError, fn ->
        Policy.validate_config!(overrides: %{"group" => %{"member" => %{"send" => 60}}})
      end
    end

    test "raises on a direct/admin override" do
      assert_raise ArgumentError, fn ->
        Policy.validate_config!(overrides: %{"direct" => %{"admin" => %{"send" => true}}})
      end
    end
  end

  describe "effective/2" do
    test "all ten actions are present" do
      %{permissions: permissions} = Policy.effective(room(), member())
      assert permissions |> Map.keys() |> Enum.sort() == Enum.sort(@actions)
    end

    test "write actions are false while frozen, past send_until or send_blocked" do
      for {r, m} <- [
            {room(%{frozen: true}), member()},
            {room(%{send_until: past()}), member()},
            {room(), member(%{send_blocked: true})}
          ] do
        %{permissions: p} = Policy.effective(r, m)
        for action <- @write, do: assert(p[action] == false)
        assert p["mute"] == true
        assert p["leave"] == true
      end
    end

    test "window actions are seconds when allowed, and everything is open for a plain member" do
      %{permissions: p, frozen: false, send_until: nil, send_blocked: false} =
        Policy.effective(room(), member())

      assert p["edit_own"] == 900
      assert p["delete_own"] == 3600
      assert p["send"] == true
      assert p["remove_member"] == false
    end

    test "reports the lock fields" do
      until = future()
      m = member(%{send_blocked: true})
      eff = Policy.effective(room(%{frozen: true, send_until: until}), m)
      assert eff.frozen == true
      assert eff.send_blocked == true
      assert eff.send_until == DateTime.to_iso8601(until)
    end

    test "the member role is used when there is no membership" do
      %{permissions: p} = Policy.effective(room(), nil)
      assert p == Policy.effective(room(), member()).permissions
      assert Policy.effective(room(), nil).send_blocked == false
    end

    test "the admin role gets remove_member in a group" do
      %{permissions: p} = Policy.effective(room(), member(%{role: "admin"}))
      assert p["remove_member"] == true
    end
  end
end
