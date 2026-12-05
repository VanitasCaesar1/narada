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
end
