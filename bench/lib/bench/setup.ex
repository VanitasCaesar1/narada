defmodule Bench.Setup do
  @moduledoc """
  Creates the run's users, rooms and tokens through the admin API.

  Rooms go through `PUT /admin/v1/rooms/by-key/:external_key` with `members`, which creates the
  users. Tokens come from `POST /admin/v1/tokens`. Every name carries a run id, so a run never
  touches the data of another run. Each user is in exactly one room.

  A failed admin call stops the run: a harness with half its users measures nothing.
  """

  alias Bench.{Api, RoomMix}

  @concurrency 32
  @token_ttl_seconds 86_400
  @peers 10

  @type user :: %{
          index: non_neg_integer(),
          subject: String.t(),
          user_id: String.t(),
          token: String.t(),
          room_id: String.t(),
          peers: [String.t()]
        }

  @doc "A short random id for one run."
  @spec run_id() :: String.t()
  def run_id, do: 4 |> :crypto.strong_rand_bytes() |> Base.encode16(case: :lower)

  @doc """
  Creates `users` users in the load profile's room mix. Returns `{users, room_mix}`, with users
  in index order. `peers` are the user ids of the other members of the user's room.
  """
  @spec users(Api.t(), pos_integer(), String.t()) :: {[user()], map()}
  def users(admin, count, run_id) do
    plan = RoomMix.plan(count)

    rooms =
      plan
      |> Enum.with_index()
      |> parallel(fn {{kind, indexes}, number} ->
        subjects = Enum.map(indexes, &subject(run_id, &1))
        room = upsert_room(admin, "bench-#{run_id}-room-#{number}", kind, subjects)
        {indexes, room}
      end)

    members_by_index =
      for {indexes, room} <- rooms, index <- indexes, into: %{} do
        {index, room}
      end

    tokens =
      0..(count - 1)
      |> Enum.to_list()
      |> parallel(fn index ->
        {index, mint(admin, subject(run_id, index))}
      end)
      |> Map.new()

    users =
      for index <- 0..(count - 1) do
        room = Map.fetch!(members_by_index, index)
        subject = subject(run_id, index)
        {user_id, token} = Map.fetch!(tokens, index)

        %{
          index: index,
          subject: subject,
          user_id: user_id,
          token: token,
          room_id: room["id"],
          peers: for(m <- room["members"], m["user_id"] != user_id, do: m["user_id"])
        }
      end

    {users, RoomMix.summarize(plan)}
  end

  @doc """
  Creates one user in `rooms` rooms (groups of the user, an admin, and one of a few shared
  peers), for the sync scenario. Returns the user's token and the room count.
  """
  @spec sync_account(Api.t(), pos_integer(), String.t()) :: %{
          token: String.t(),
          rooms: pos_integer()
        }
  def sync_account(admin, rooms, run_id) do
    owner = "bench-#{run_id}-sync-owner"

    1..rooms
    |> parallel(fn number ->
      peer = "bench-#{run_id}-sync-peer-#{rem(number, @peers)}"
      upsert_room(admin, "bench-#{run_id}-sync-room-#{number}", :group, [owner, peer])
    end)

    {_user_id, token} = mint(admin, owner)
    %{token: token, rooms: rooms}
  end

  defp subject(run_id, index), do: "bench-#{run_id}-u#{index}"

  # In a group the first subject is the admin; a direct room has no roles.
  defp upsert_room(admin, key, kind, subjects) do
    members =
      case kind do
        :direct -> Enum.map(subjects, &%{subject: &1})
        :group -> subjects |> Enum.with_index() |> Enum.map(&group_member/1)
      end

    body = %{kind: Atom.to_string(kind), members: members}

    case Api.request(admin, :put, "/admin/v1/rooms/by-key/#{key}", body) do
      {:ok, _status, %{"data" => room}} -> room
      {:error, code} -> raise "setup: room #{key} failed: #{code}"
    end
  end

  defp group_member({subject, 0}), do: %{subject: subject, role: "admin"}
  defp group_member({subject, _}), do: %{subject: subject, role: "member"}

  defp mint(admin, subject) do
    case Api.request(admin, :post, "/admin/v1/tokens", %{
           subject: subject,
           ttl_seconds: @token_ttl_seconds
         }) do
      {:ok, _status, %{"data" => %{"token" => token, "user_id" => user_id}}} -> {user_id, token}
      {:error, code} -> raise "setup: token for #{subject} failed: #{code}"
    end
  end

  defp parallel(items, fun) do
    Bench.TaskSupervisor
    |> Task.Supervisor.async_stream_nolink(items, fun,
      max_concurrency: @concurrency,
      timeout: 120_000,
      ordered: true
    )
    |> Enum.map(fn
      {:ok, result} -> result
      {:exit, {%RuntimeError{message: message}, _stacktrace}} -> raise message
      {:exit, reason} -> raise "setup failed: #{inspect(reason)}"
    end)
  end
end
