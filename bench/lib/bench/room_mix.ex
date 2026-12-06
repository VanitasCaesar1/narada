defmodule Bench.RoomMix do
  @moduledoc """
  Splits users into rooms for the load profile: 70 % of the users sit in direct chats and 30 %
  in groups of 3 to 20 members. Every user is in exactly one room.

  The split is by users, not by rooms, because every user holds one room channel and sends
  evenly: it is the users that carry the load. The report records the mix that was used.

  `plan/2` is pure: the same user count and seed give the same plan. A room is
  `{kind, [user_index]}`, with indexes from `0` to `users - 1`.
  """

  @direct_share 0.7
  @min_group 3
  @max_group 20

  @type kind :: :direct | :group
  @type room :: {kind(), [non_neg_integer()]}

  @doc "The rooms for `users` users (at least 2)."
  @spec plan(pos_integer(), integer()) :: [room()]
  def plan(users, seed \\ 1) when is_integer(users) and users >= 2 do
    state = :rand.seed_s(:exsss, {seed, seed + 1, seed + 2})
    {direct, group} = split(users)
    {sizes, _state} = group_sizes(group, state, [])
    shapes = List.duplicate({:direct, 2}, div(direct, 2)) ++ Enum.map(sizes, &group_shape/1)

    {rooms, []} =
      Enum.map_reduce(shapes, Enum.to_list(0..(users - 1)), fn {kind, size}, acc ->
        {members, rest} = Enum.split(acc, size)
        {{kind, members}, rest}
      end)

    rooms
  end

  @doc """
  The number of users in direct rooms and in groups for `users` users. A remainder too small
  for a group is made up from direct users; two users alone are one direct room.
  """
  @spec split(pos_integer()) :: {non_neg_integer(), non_neg_integer()}
  def split(users) do
    direct = div(trunc(users * @direct_share), 2) * 2
    group = users - direct

    if group in 1..(@min_group - 1) and direct >= 2,
      do: {direct - 2, group + 2},
      else: {direct, group}
  end

  @doc "The recorded mix of a plan: room and user counts by kind and the group size range."
  @spec summarize([room()]) :: map()
  def summarize(rooms) do
    direct_users = Enum.sum(for {:direct, members} <- rooms, do: length(members))
    groups = for {:group, members} <- rooms, do: length(members)
    users = direct_users + Enum.sum(groups)

    %{
      "direct_rooms" => div(direct_users, 2),
      "group_rooms" => length(groups),
      "direct_users" => direct_users,
      "group_users" => Enum.sum(groups),
      "group_size_min" => if(groups == [], do: nil, else: Enum.min(groups)),
      "group_size_max" => if(groups == [], do: nil, else: Enum.max(groups)),
      "direct_user_share" => if(users == 0, do: 0.0, else: Float.round(direct_users / users, 4))
    }
  end

  # Two users with nobody to borrow from (users = 2) are a direct room.
  defp group_shape(2), do: {:direct, 2}
  defp group_shape(size), do: {:group, size}

  defp group_sizes(0, state, acc), do: {Enum.reverse(acc), state}

  defp group_sizes(remaining, state, acc) when remaining < @min_group,
    do: {Enum.reverse([remaining | acc]), state}

  defp group_sizes(remaining, state, acc) do
    {draw, state} = :rand.uniform_s(@max_group - @min_group + 1, state)
    size = @min_group - 1 + draw

    size =
      cond do
        size >= remaining -> remaining
        remaining - size >= @min_group -> size
        remaining <= @max_group -> remaining
        true -> remaining - @min_group
      end

    group_sizes(remaining - size, state, [size | acc])
  end
end
