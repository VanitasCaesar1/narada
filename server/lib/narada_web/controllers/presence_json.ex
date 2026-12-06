defmodule NaradaWeb.PresenceJSON do
  @moduledoc """
  The account presence shapes: a user's `presence` status, the `presence:` join reply, the
  replies to `query`, `intent:set` and `activity:set`, and the `presence.updated` event.
  Room presence (`presence_state`, `presence_diff`) is Phoenix's own format.
  """

  @type status :: %{status: String.t(), intent: String.t(), version: integer()}

  @doc "One user's effective status, as `Narada.Presence.statuses/1` returns it."
  @spec status(map()) :: status()
  def status(%{status: status, intent: intent, version: version}),
    do: %{status: status, intent: intent, version: version}

  @doc "A map of `user_id => status`."
  @spec users(%{String.t() => map()}) :: %{String.t() => status()}
  def users(users), do: Map.new(users, fn {user_id, status} -> {user_id, status(status)} end)

  @doc "The reply to a `presence:<user_id>` join."
  @spec join_reply(%{intent: String.t(), version: integer(), users: map()}) :: map()
  def join_reply(%{intent: intent, version: version, users: users}),
    do: %{intent: intent, version: version, users: users(users)}

  @doc "The reply to `query`."
  @spec query_reply(map()) :: %{users: map()}
  def query_reply(users), do: %{users: users(users)}

  @doc "The reply to `intent:set`."
  @spec intent_reply(%{intent: String.t(), version: integer()}, String.t()) :: map()
  def intent_reply(%{intent: intent, version: version}, status),
    do: %{intent: intent, version: version, status: status}

  @doc "The reply to `activity:set`."
  @spec activity_reply(String.t(), String.t()) :: map()
  def activity_reply(activity, status), do: %{activity: activity, status: status}

  @doc "The payload of `presence.updated`."
  @spec updated(String.t(), map()) :: map()
  def updated(user_id, status), do: status |> status() |> Map.put(:user_id, user_id)
end
