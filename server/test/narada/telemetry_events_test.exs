defmodule Narada.TelemetryEventsTest do
  use Narada.DataCase, async: false

  import ExUnit.CaptureLog

  alias Narada.Chat
  alias Narada.Chat.MessageParams.Send

  setup do
    sender_id = Ecto.UUID.generate()
    room = direct_room_fixture(sender_id, Ecto.UUID.generate())
    test_pid = self()

    :telemetry.attach_many(
      "telemetry-events-test-#{inspect(test_pid)}",
      [[:narada, :message, :send, :stop], [:narada, :ledger, :dispatch]],
      fn event, measurements, metadata, _ ->
        send(test_pid, {:telemetry, event, measurements, metadata})
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach("telemetry-events-test-#{inspect(test_pid)}") end)

    %{room: room, sender_id: sender_id}
  end

  test "a send emits the send and dispatch events once", %{room: room, sender_id: sender_id} do
    assert {:ok, _message} = Chat.send_message(room.id, sender_id, %Send{body: "hi"})

    assert_receive {:telemetry, [:narada, :message, :send, :stop], %{duration: duration},
                    %{replayed: false, attachment_count: 0}}

    assert is_integer(duration) and duration > 0

    assert_receive {:telemetry, [:narada, :ledger, :dispatch], %{insert_to_broadcast_us: us},
                    %{type: "message.created"}}

    assert is_integer(us) and us >= 0
    refute_receive {:telemetry, _, _, _}, 50
  end

  test "a resend emits the send event with replayed true and no dispatch", context do
    %{room: room, sender_id: sender_id} = context
    attrs = %Send{body: "again", client_message_id: Ecto.UUID.generate()}

    assert {:ok, _} = Chat.send_message(room.id, sender_id, attrs)
    assert_receive {:telemetry, [:narada, :message, :send, :stop], _, %{replayed: false}}
    assert_receive {:telemetry, [:narada, :ledger, :dispatch], _, _}

    assert {:ok, _} = Chat.send_message(room.id, sender_id, attrs)
    assert_receive {:telemetry, [:narada, :message, :send, :stop], _, %{replayed: true}}
    refute_receive {:telemetry, _, _, _}, 50
  end

  test "an admin send emits the send event", %{room: room, sender_id: sender_id} do
    assert {:ok, _, :created} =
             Chat.send_server_message(room, sender_id, %Send{body: "from the host"})

    assert_receive {:telemetry, [:narada, :message, :send, :stop], _,
                    %{replayed: false, attachment_count: 0}}

    assert_receive {:telemetry, [:narada, :ledger, :dispatch], _, _}
  end

  test "bench metrics log one summary line per interval", %{room: room, sender_id: sender_id} do
    # The test environment logs warnings and above; the summary line is info.
    Logger.configure(level: :info)
    on_exit(fn -> Logger.configure(level: :warning) end)

    log =
      capture_log(fn ->
        start_supervised!({Narada.BenchMetrics, interval_ms: 200})
        assert {:ok, _} = Chat.send_message(room.id, sender_id, %Send{body: "measured"})
        Process.sleep(260)
      end)

    lines = log |> String.split("\n") |> Enum.filter(&String.contains?(&1, "bench_metrics"))
    assert [line] = lines

    json =
      line |> String.split("{", parts: 2) |> List.last() |> then(&("{" <> &1)) |> Jason.decode!()

    assert json["tag"] == "bench_metrics"
    assert %{"count" => 1, "median" => median, "p95" => _, "p99" => _} = json["message_send"]
    assert is_integer(median)
    assert %{"count" => 1} = json["ledger_dispatch"]
  end
end
