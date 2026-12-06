defmodule Bench.OptionsTest do
  use ExUnit.Case, async: true

  alias Bench.Options

  @base ~w(--url http://narada:4000/ --report /tmp/report.json)

  defp parse(args), do: Options.parse(args)

  test "the defaults are the full-size values of each scenario" do
    {:ok, connections} = parse(["--scenario", "connections" | @base])
    assert %{users: 25_000, ramp: 500, duration: 600, rate: 0} = connections

    {:ok, throughput} = parse(["--scenario", "throughput" | @base])
    assert %{users: 25_000, ramp: 500, duration: 600, rate: 1_000} = throughput

    {:ok, sync} = parse(["--scenario", "sync" | @base])
    assert %{sync_rooms: 1_000, sync_runs: 20} = sync

    {:ok, mixed} = parse(["--scenario", "mixed" | @base])

    assert %{users: 25_000, rate: 1_000, duration: 600, sync_rooms: 1_000, sync_interval: 60} =
             mixed
  end

  test "options scale a scenario" do
    {:ok, options} =
      parse(
        ~w(--scenario mixed --users 50 --rate 10 --duration 60 --ramp 25 --sync-rooms 200) ++
          @base
      )

    assert %{users: 50, rate: 10, duration: 60, ramp: 25, sync_rooms: 200, sync_interval: 60} =
             options
  end

  test "the url loses a trailing slash and the report path is kept" do
    {:ok, options} = parse(["--scenario", "sync" | @base])
    assert options.url == "http://narada:4000"
    assert options.report == "/tmp/report.json"
    assert options.server_stats == nil
    assert options.strict == false
  end

  test "server stats and strict are passed through" do
    {:ok, options} = parse(["--scenario", "sync", "--server-stats", "s.json", "--strict" | @base])
    assert options.server_stats == "s.json"
    assert options.strict
  end

  test "the scenario, url and report are required" do
    assert {:error, "--scenario is required"} = parse(@base)
    assert {:error, "--url is required"} = parse(~w(--scenario sync --report r.json))
    assert {:error, "--report is required"} = parse(~w(--scenario sync --url http://h:1))
  end

  test "refuses an unknown scenario, option or argument" do
    assert {:error, "unknown scenario" <> _} = parse(["--scenario", "soak" | @base])

    assert {:error, "invalid option: --bogus"} =
             parse(["--scenario", "sync", "--bogus", "1" | @base])

    assert {:error, "unexpected argument: extra"} = parse(["--scenario", "sync", "extra" | @base])
  end

  test "refuses values that cannot run" do
    assert {:error, "--users must be at least 2"} = parse(~w(--scenario mixed --users 1) ++ @base)

    assert {:error, "--rate must be at least 1"} =
             parse(~w(--scenario throughput --rate 0) ++ @base)

    assert {:error, "--duration must be at least 1"} =
             parse(~w(--scenario mixed --duration 0) ++ @base)

    assert {:error, "--url must be an http(s) URL"} =
             parse(~w(--scenario sync --url ftp://x --report r))
  end

  test "connections needs no rate, sync needs no users" do
    assert {:ok, _} = parse(["--scenario", "connections" | @base])
    assert {:ok, _} = parse(["--scenario", "sync" | @base])
  end
end
