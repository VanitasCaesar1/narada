defmodule Bench.Sync do
  @moduledoc """
  One complete first sync of an account: `GET /api/v1/sync` without a cursor, then every page
  until `has_more` is false. The duration covers all pages.
  """

  alias Bench.{Api, Metrics}

  @page_limit 200

  @doc """
  Runs one sync with the bearer `token` and expects `rooms` rooms. Returns the duration in
  milliseconds, or `nil` when it failed (the failure is counted by code).
  """
  @spec run(String.t(), String.t(), pos_integer()) :: float() | nil
  def run(url, token, rooms) do
    api = Api.new(url, token)
    started = System.monotonic_time(:microsecond)

    case pages(api, nil, 0) do
      {:ok, ^rooms} ->
        (System.monotonic_time(:microsecond) - started) / 1000

      {:ok, _other} ->
        Metrics.error("sync_incomplete")
        nil

      {:error, code} ->
        Metrics.error(code)
        nil
    end
  end

  defp pages(api, cursor, count) do
    query =
      "?limit=#{@page_limit}" <>
        if(cursor, do: "&cursor=" <> URI.encode_www_form(cursor), else: "")

    case Api.request(api, :get, "/api/v1/sync" <> query) do
      {:ok, _status, %{"data" => %{"rooms" => rooms}, "has_more" => true} = page} ->
        pages(api, page["next_cursor"], count + length(rooms))

      {:ok, _status, %{"data" => %{"rooms" => rooms}}} ->
        {:ok, count + length(rooms)}

      {:error, _code} = error ->
        error
    end
  end
end
