defmodule Narada.TimestampTest do
  use ExUnit.Case, async: true

  alias Narada.Timestamp

  test "nil stays nil" do
    assert Timestamp.encode(nil) == nil
  end

  test "any precision is padded to six fractional digits" do
    assert Timestamp.encode(~U[2026-12-01 09:30:00Z]) == "2026-12-01T09:30:00.000000Z"
    assert Timestamp.encode(~U[2026-12-01 09:30:00.1Z]) == "2026-12-01T09:30:00.100000Z"
    assert Timestamp.encode(~U[2026-12-01 09:30:00.123Z]) == "2026-12-01T09:30:00.123000Z"
    assert Timestamp.encode(~U[2026-12-01 09:30:00.123456Z]) == "2026-12-01T09:30:00.123456Z"
  end

  test "a value in another offset is converted to UTC" do
    local = %DateTime{
      year: 2026,
      month: 12,
      day: 1,
      hour: 11,
      minute: 30,
      second: 0,
      microsecond: {250, 6},
      time_zone: "Europe/Test",
      zone_abbr: "TST",
      utc_offset: 7200,
      std_offset: 0
    }

    assert Timestamp.encode(local) == "2026-12-01T09:30:00.000250Z"
  end
end
