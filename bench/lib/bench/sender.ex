defmodule Bench.Sender do
  @moduledoc """
  Holds the target send rate over `POST /api/v1/rooms/:room_id/messages`.

  Sends are open loop: each one runs in its own task, so a slow server does not slow the
  sender down, and the rate is the one the profile asks for. Senders are drawn evenly: the users
  are shuffled once and taken in turn. Every send has a fresh `client_message_id`.

  The send time for the send-to-receive latency is taken just before the HTTP request. At most
  `@max_in_flight` sends are open at once; one more is skipped and counted as the error
  `send_skipped`, because the rate was then not held.
  """

  alias Bench.{Api, Client, Metrics}

  @tick_ms 10
  @max_in_flight 5_000

  @doc """
  Sends `rate` messages per second for `duration_s` seconds, then waits for open sends to end.
  Returns `%{attempted, elapsed_s}`.
  """
  @spec run([Bench.Setup.user()], String.t(), pos_integer(), pos_integer()) :: map()
  def run(users, url, rate, duration_s) do
    order = users |> Enum.shuffle() |> List.to_tuple()
    started = System.monotonic_time(:microsecond)
    duration_us = duration_s * 1_000_000

    attempted = loop(order, url, rate, started, duration_us, 0)
    await_open_sends()
    %{attempted: attempted, elapsed_s: (System.monotonic_time(:microsecond) - started) / 1.0e6}
  end

  defp loop(order, url, rate, started, duration_us, sent) do
    elapsed = min(System.monotonic_time(:microsecond) - started, duration_us)
    due = trunc(elapsed * rate / 1_000_000)

    sent =
      Enum.reduce(sent..(due - 1)//1, sent, fn n, count ->
        start_send(elem(order, rem(n, tuple_size(order))), url)
        count + 1
      end)

    if elapsed >= duration_us do
      sent
    else
      Process.sleep(@tick_ms)
      loop(order, url, rate, started, duration_us, sent)
    end
  end

  defp start_send(user, url) do
    if Metrics.get(:in_flight) >= @max_in_flight do
      Metrics.error("send_skipped")
      Metrics.incr(:sends_failed)
    else
      Metrics.incr(:in_flight)

      {:ok, _pid} =
        Task.Supervisor.start_child(Bench.TaskSupervisor, fn -> send_message(user, url) end)
    end
  end

  defp send_message(user, url) do
    cmid = uuid()
    api = Api.new(url, user.token)
    body = %{client_message_id: cmid, body: "bench " <> cmid}
    path = "/api/v1/rooms/#{user.room_id}/messages"

    Metrics.record_send(cmid, System.monotonic_time(:microsecond), user.peers)
    Client.note_sent(user.user_id)

    case Api.request(api, :post, path, body) do
      {:ok, _status, _body} ->
        Metrics.incr(:sends_ok)

      {:error, code} ->
        Metrics.error(code)
        Metrics.incr(:sends_failed)
    end
  after
    Metrics.incr(:in_flight, -1)
  end

  defp await_open_sends do
    deadline = System.monotonic_time(:millisecond) + 60_000

    Stream.repeatedly(fn ->
      Process.sleep(50)
      Metrics.get(:in_flight)
    end)
    |> Enum.find(&(&1 <= 0 or System.monotonic_time(:millisecond) > deadline))
  end

  @doc "A random version 4 UUID in the lowercase form the server requires."
  @spec uuid() :: String.t()
  def uuid do
    <<a::32, b::16, _::4, c::12, _::2, d::14, e::48>> = :crypto.strong_rand_bytes(16)

    [<<a::32>>, <<b::16>>, <<4::4, c::12>>, <<2::2, d::14>>, <<e::48>>]
    |> Enum.map_join("-", &Base.encode16(&1, case: :lower))
  end
end
