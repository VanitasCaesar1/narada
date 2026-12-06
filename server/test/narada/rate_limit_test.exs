defmodule Narada.RateLimitTest do
  use ExUnit.Case, async: false

  alias Narada.Chat.ReactionPolicy
  alias Narada.RateLimit

  test "reactions are one short emoji sequence, never text" do
    for emoji <- ["👍", "❤️", "🙏🏽", "👨‍👩‍👧", "🇮🇳", "✅"], do: assert(ReactionPolicy.validate(emoji) == :ok)

    for bad <- ["", " ", "ok", "👍👍👍", "👍 ", String.duplicate("a", 300), nil],
        do: assert(ReactionPolicy.validate(bad) == {:error, :invalid_reaction})
  end

  test "each user gets a minute's allowance per action" do
    user = "rate-#{System.unique_integer([:positive])}"
    results = for _ <- 1..41, do: RateLimit.check(user, :send)
    assert Enum.count(results, &(&1 == :ok)) == 40
    assert List.last(results) == {:error, :rate_limited}
    assert RateLimit.check(user, :reaction) == :ok
    assert RateLimit.check("other-#{user}", :send) == :ok
  end

  test "upload allocation allows 20 a minute" do
    user = "upload-#{System.unique_integer([:positive])}"
    results = for _ <- 1..21, do: RateLimit.check(user, :upload)
    assert Enum.count(results, &(&1 == :ok)) == 20
    assert List.last(results) == {:error, :rate_limited}
  end

  test "every class has a default and its own count" do
    assert Narada.Limits.rate_limits() == %{
             send: 40,
             reaction: 60,
             upload: 20,
             typing: 60,
             read: 600,
             write: 120,
             sync: 120,
             socket_ticket: 30,
             receipt: 600,
             presence: 60
           }

    assert Enum.sort(RateLimit.actions()) == Enum.sort(Map.keys(Narada.Limits.rate_limits()))

    for {class, limit} <- Narada.Limits.rate_limits() do
      user = "class-#{class}-#{System.unique_integer([:positive])}"
      results = for _ <- 1..(limit + 1), do: RateLimit.check(user, class)
      assert Enum.count(results, &(&1 == :ok)) == limit
      assert List.last(results) == {:error, :rate_limited}

      other = Enum.find(RateLimit.actions(), &(&1 != class))
      assert RateLimit.check(user, other) == :ok
    end
  end

  test "retry_after is the whole seconds left in the window, at least 1" do
    assert RateLimit.retry_after(0) == 60
    assert RateLimit.retry_after(1) == 60
    assert RateLimit.retry_after(59_000) == 1
    assert RateLimit.retry_after(59_001) == 1
    assert RateLimit.retry_after(59_999) == 1
    assert RateLimit.retry_after(60_000) == 60
    assert RateLimit.retry_after(-1) == 1
    assert RateLimit.retry_after(-60_001) == 1
    assert RateLimit.retry_after() in 1..60
  end

  describe "operator limits" do
    alias Narada.TestEnv

    test "a lowered limit applies" do
      TestEnv.put(Narada.RateLimit, limits: %{send: 2})
      user = "lowered-#{System.unique_integer([:positive])}"

      assert [:ok, :ok, {:error, :rate_limited}] =
               for(_ <- 1..3, do: RateLimit.check(user, :send))

      # Actions without a setting keep their defaults.
      assert Narada.Limits.rate_limit(:reaction) == 60
    end

    test "a limit of 0 never limits" do
      TestEnv.put(Narada.RateLimit, limits: %{send: 0})
      user = "off-#{System.unique_integer([:positive])}"
      assert Enum.all?(1..200, fn _ -> RateLimit.check(user, :send) == :ok end)
    end
  end
end
