defmodule Narada.Timestamp do
  @moduledoc """
  The one wire form of a timestamp: RFC 3339 in UTC with six fractional digits and a `Z`,
  for example `"2026-12-01T09:30:00.123400Z"`.

  Every timestamp a client sees goes through `encode/1`: response bodies, channel replies,
  events and the `jsonb` payloads stored in the ledger. The fixed width makes timestamps
  compare as strings.
  """

  @doc """
  Renders a `DateTime` in UTC with microsecond precision, whatever precision it carries.
  `nil` stays `nil`, so an optional timestamp encodes to JSON `null`.
  """
  @spec encode(DateTime.t() | nil) :: String.t() | nil
  def encode(nil), do: nil

  def encode(%DateTime{} = datetime) do
    {:ok, utc} = DateTime.shift_zone(datetime, "Etc/UTC")
    {microseconds, _precision} = utc.microsecond
    DateTime.to_iso8601(%{utc | microsecond: {microseconds, 6}})
  end
end
