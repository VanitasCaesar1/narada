defmodule Bench.ReportTest do
  use ExUnit.Case, async: true

  alias Bench.{Options, Report}

  describe "validity/1" do
    test "valid up to and including 70 % CPU" do
      assert Report.validity([12.5, 40.0, 70.0]) == {true, []}
    end

    test "invalid when any sample is above 70 %" do
      assert {false, [reason]} = Report.validity([12.5, 70.1, 30.0])
      assert reason =~ "70.1"
    end

    test "invalid when the CPU was not measured" do
      assert {false, [_reason]} = Report.validity([])
    end
  end

  describe "server_section/1" do
    test "is nil without a stats file" do
      assert Report.server_section(nil) == nil
    end

    test "summarises the containers and the bench_metrics lines" do
      stats = %{
        "containers" => %{
          "narada" => [
            %{"t" => "t1", "cpu_percent" => 100.0, "mem_bytes" => 1_000},
            %{"t" => "t2", "cpu_percent" => 300.0, "mem_bytes" => 3_000}
          ],
          "postgres" => []
        },
        "bench_metrics" => [
          %{
            "message_send" => %{"count" => 10, "median" => 100, "p95" => 200, "p99" => 300},
            "ledger_dispatch" => %{"count" => 0, "median" => nil, "p95" => nil, "p99" => nil}
          },
          %{
            "message_send" => %{"count" => 30, "median" => 200, "p95" => 250, "p99" => 900},
            "ledger_dispatch" => %{"count" => 5, "median" => 7, "p95" => 8, "p99" => 9}
          }
        ]
      }

      section = Report.server_section(stats)

      narada = section["containers"]["narada"]
      assert %{"cpu_percent_max" => 300.0, "cpu_percent_mean" => 200.0} = narada
      assert narada["rss_bytes_max"] == 3_000

      assert section["containers"]["postgres"]["cpu_percent_max"] == nil

      assert section["bench_metrics"]["message_send"] == %{
               "count" => 40,
               "intervals" => 2,
               "median_us" => 175.0,
               "p95_us_max" => 250,
               "p99_us_max" => 900
             }

      assert section["bench_metrics"]["ledger_dispatch"]["count"] == 5
    end
  end

  test "build/4 carries the fields of the report" do
    {:ok, options} =
      Options.parse(~w(--scenario throughput --users 10 --rate 5 --duration 3 --url http://h:1
        --report /tmp/x.json))

    result = %{
      room_mix: %{"direct_rooms" => 5},
      connections: %{started: 10, ready: 10, failed: 0, held: 10, peak: 10, ramp_s: 1.0},
      sends: %{attempted: 15, ok: 15, elapsed_s: 3.0},
      delivery: %{samples: [1.0, 2.0, 3.0, 4.0], undelivered: 1, messages: 2},
      window: %{cpu: [10.0, 20.0], connected: [10, 10]},
      phases: %{setup_s: 0.5, ramp_s: 1.0, hold_s: 3.0}
    }

    times = %{started_at: "a", finished_at: "b"}
    report = Report.build(options, result, nil, times)

    assert report["scenario"] == "throughput"

    assert report["options"] == %{
             "scenario" => "throughput",
             "users" => 10,
             "rate" => 5,
             "ramp" => 500,
             "duration" => 3
           }

    assert report["room_mix"] == %{"direct_rooms" => 5}
    assert report["connections"]["held"] == 10
    assert report["sends"]["per_second"] == 5.0

    assert %{"median" => 2.0, "p95" => 4.0, "p99" => 4.0, "samples" => 4, "messages" => 2} =
             report["send_to_receive_ms"]

    assert report["undelivered"] == 1
    assert report["first_sync_ms"] == nil
    assert report["load_machine"]["cpu_percent_max"] == 20.0
    assert report["valid"] == true
    assert Jason.encode!(report)
  end

  test "build/4 marks a saturated load machine invalid and reports first syncs" do
    {:ok, options} = Options.parse(~w(--scenario sync --url http://h:1 --report /tmp/x.json))

    result = %{
      sync_ms: [30.0, 10.0, 20.0],
      window: %{cpu: [71.0], connected: []},
      phases: %{setup_s: 1.0, ramp_s: 0.0, hold_s: 1.0}
    }

    report = Report.build(options, result, nil, %{started_at: "a", finished_at: "b"})

    assert report["valid"] == false
    assert %{"runs" => 3, "median" => 20.0, "slowest" => 30.0} = report["first_sync_ms"]
  end

  describe "Bench.Run.failures/1" do
    test "a clean report has none" do
      report = %{
        "errors" => %{},
        "undelivered" => 0,
        "connections" => %{"held" => 5, "started" => 5}
      }

      assert Bench.Run.failures(report) == []
    end

    test "errors, undelivered messages and lost connections each fail a strict run" do
      report = %{
        "errors" => %{"rate_limited" => 2},
        "undelivered" => 1,
        "connections" => %{"held" => 4, "started" => 5}
      }

      assert length(Bench.Run.failures(report)) == 3
    end
  end
end
