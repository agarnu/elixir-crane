# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CostLedgerWeekTest do
  use ExUnit.Case, async: true

  alias Crane.CostLedger

  defp ms(%DateTime{} = dt), do: DateTime.to_unix(dt, :millisecond)

  test "the weekly window starts on Monday 00:00 UTC" do
    monday = ms(~U[2026-03-30 00:00:00Z])

    assert CostLedger.week_start_ms(monday) == monday
    assert CostLedger.week_start_ms(ms(~U[2026-03-30 00:00:00.001Z])) == monday
    assert CostLedger.week_start_ms(ms(~U[2026-04-01 13:00:00Z])) == monday
    assert CostLedger.week_start_ms(ms(~U[2026-04-05 23:59:59.999Z])) == monday
    assert CostLedger.week_start_ms(ms(~U[2026-04-06 00:00:00Z])) == ms(~U[2026-04-06 00:00:00Z])
  end

  test "the window does not move across a daylight-saving change or a year end" do
    assert CostLedger.week_start_ms(ms(~U[2026-10-25 12:00:00Z])) == ms(~U[2026-10-19 00:00:00Z])
    assert CostLedger.week_start_ms(ms(~U[2026-11-01 12:00:00Z])) == ms(~U[2026-10-26 00:00:00Z])
    assert CostLedger.week_start_ms(ms(~U[2027-01-01 08:00:00Z])) == ms(~U[2026-12-28 00:00:00Z])
  end

  test "envelopes derived from a monthly cap keep the default shares" do
    assert %{api: %{monthly: 20_000_000, weekly: 7_000_000, daily: 2_100_000}} =
             CostLedger.envelopes_for_monthly(20_000_000)
  end
end
