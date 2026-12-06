defmodule Narada.Policy do
  @moduledoc """
  Authorization for room actions.

  Two built-in profiles, one per room kind (`direct`, `group`), map a member's
  role to its permissions. A permission is `true`, `false` or absent (not
  permitted), or a window in whole seconds (allowed while `ctx.age_seconds`
  is at most the window). Config may override values with

      config :narada, Narada.Policy, overrides: %{"group" => %{"member" => %{"edit_own" => 300}}}

  and the overrides are deep-merged over the defaults whenever they are read.

  A frozen room, a past `send_until` and a `send_blocked` member lock the write
  actions (`send`, `react`, `edit_own`, `delete_own`). Per-viewer actions such as
  `hide_message`, `hide_room`, `mute` and `archive` stay available; a deployment that
  wants one disabled sets its permission to `false` in the overrides.
  """

  @actions ~w(send react edit_own delete_own hide_message hide_room mute archive leave remove_member)
  @window_actions ~w(edit_own delete_own)
  # Actions that change what other members see. Hiding a message, like hiding a room,
  # muting or archiving, only changes the caller's own view, so the locks never apply to it.
  @write_actions ~w(send react edit_own delete_own)
  @kinds ~w(direct group)
  @roles ~w(admin member)

  @member_group %{
    "send" => true,
    "react" => true,
    "edit_own" => 900,
    "delete_own" => 3600,
    "hide_message" => true,
    "hide_room" => true,
    "mute" => true,
    "archive" => true,
    "leave" => true,
    "remove_member" => false
  }

  @defaults %{
    "direct" => %{
      "member" => %{@member_group | "leave" => false}
    },
    "group" => %{
      "member" => @member_group,
      "admin" => %{@member_group | "remove_member" => true}
    }
  }

  @type action :: String.t()

  @doc "The ten policy actions."
  def actions, do: @actions

  @doc "The built-in profiles, without overrides."
  def defaults, do: @defaults

  @doc "The merged profile (role to permissions) for a room kind."
  def profile(kind) when is_atom(kind) and not is_nil(kind), do: profile(Atom.to_string(kind))

  def profile(kind) do
    base = Map.get(@defaults, kind, %{})
    over = Map.get(overrides(), kind, %{})
    deep_merge(base, over)
  end

  @doc """
  Authorizes `action` for `member` in `room`. Returns `:ok` or `{:error, reason}` where reason
  is `:not_member` (no active membership), `:room_frozen`, `:send_blocked`,
  `:send_window_closed`, `:not_permitted`, or `:edit_window_closed` / `:delete_window_closed`
  (the action's window has elapsed).
  """
  def authorize(room, member, action, ctx \\ %{}) do
    action = to_string(action)

    cond do
      not active?(member) ->
        {:error, :not_member}

      action in @write_actions and Map.get(room, :frozen) == true ->
        {:error, :room_frozen}

      action in @write_actions and Map.get(member, :send_blocked) == true ->
        {:error, :send_blocked}

      action in @write_actions and past_send_until?(room) ->
        {:error, :send_window_closed}

      true ->
        check_permission(permission(room, member, action), action, ctx)
    end
  end

  @doc "The `policy` payload object for `member` (nil for no membership) in `room`."
  def effective(room, member) do
    locked = write_locked?(room, member)

    permissions =
      Map.new(@actions, fn action ->
        value = permission(room, member, action) || false
        value = if locked and action in @write_actions, do: false, else: value
        {action, value}
      end)

    %{
      permissions: permissions,
      frozen: Map.get(room, :frozen) == true,
      send_until: format_datetime(Map.get(room, :send_until)),
      send_blocked: member != nil and Map.get(member, :send_blocked) == true
    }
  end

  @doc """
  Validates the `Narada.Policy` keyword list. Raises `ArgumentError` on a bad
  override so a bad config stops the boot.
  """
  def validate_config!(config) when is_list(config) do
    case Keyword.get(config, :overrides, %{}) do
      overrides when is_map(overrides) ->
        Enum.each(overrides, fn {kind, roles} -> validate_kind!(kind, roles) end)

      other ->
        fail!("overrides must be a map, got: #{inspect(other)}")
    end

    :ok
  end

  def validate_config!(other), do: fail!("config must be a keyword list, got: #{inspect(other)}")

  # --- internals ---

  defp validate_kind!(kind, roles) do
    kind in @kinds or fail!("unknown room kind #{inspect(kind)}")
    is_map(roles) or fail!("overrides for kind #{inspect(kind)} must be a map")

    Enum.each(roles, fn {role, actions} ->
      role in @roles or fail!("unknown role #{inspect(role)}")

      Map.has_key?(Map.fetch!(@defaults, kind), role) or
        fail!("role #{inspect(role)} is not part of the #{kind} profile")

      is_map(actions) or fail!("overrides for #{kind}/#{role} must be a map")
      Enum.each(actions, fn {action, value} -> validate_value!(kind, role, action, value) end)
    end)
  end

  defp validate_value!(kind, role, action, value) do
    where = "#{kind}/#{role}/#{inspect(action)}"
    action in @actions or fail!("unknown action #{inspect(action)}")

    cond do
      is_boolean(value) ->
        :ok

      is_integer(value) and value > 0 and action in @window_actions ->
        :ok

      is_integer(value) and action in @window_actions ->
        fail!("window for #{where} must be positive")

      is_integer(value) ->
        fail!("#{where} is not a window action, so it takes true or false")

      true ->
        fail!("value for #{where} must be true, false or a positive integer")
    end
  end

  defp fail!(message), do: raise(ArgumentError, "invalid Narada.Policy config: " <> message)

  defp overrides do
    :narada |> Application.get_env(__MODULE__, []) |> Keyword.get(:overrides, %{})
  end

  defp active?(nil), do: false
  defp active?(member), do: is_nil(Map.get(member, :left_sequence))

  defp past_send_until?(room) do
    case Map.get(room, :send_until) do
      nil -> false
      %DateTime{} = until -> DateTime.compare(DateTime.utc_now(), until) == :gt
    end
  end

  defp write_locked?(room, member) do
    Map.get(room, :frozen) == true or past_send_until?(room) or
      (member != nil and Map.get(member, :send_blocked) == true)
  end

  defp permission(room, member, action) do
    role = if member, do: Map.get(member, :role) || "member", else: "member"

    room
    |> Map.get(:kind)
    |> profile()
    |> Map.get(role, %{})
    |> Map.get(action)
  end

  defp check_permission(value, _action, _ctx) when value in [nil, false],
    do: {:error, :not_permitted}

  defp check_permission(true, _action, _ctx), do: :ok

  defp check_permission(window, action, ctx) when is_integer(window) do
    case Map.fetch(ctx, :age_seconds) do
      {:ok, age} when age > window -> {:error, window_closed(action)}
      {:ok, _age} -> :ok
      :error -> raise ArgumentError, "ctx.age_seconds is required for window action #{action}"
    end
  end

  defp window_closed("edit_own"), do: :edit_window_closed
  defp window_closed("delete_own"), do: :delete_window_closed

  defp format_datetime(nil), do: nil
  defp format_datetime(%DateTime{} = dt), do: Narada.Timestamp.encode(dt)

  defp deep_merge(left, right) do
    Map.merge(left, right, fn
      _k, l, r when is_map(l) and is_map(r) -> deep_merge(l, r)
      _k, _l, r -> r
    end)
  end
end
