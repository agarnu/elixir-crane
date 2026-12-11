# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.EventLogDurableReadTest do
  @moduledoc false
  use ExUnit.Case, async: false

  @moduletag :db

  alias Crane.DurableLog
  alias Crane.EventLog

  defp populated_stream(n) do
    stream = "test:eventlog:read:#{System.unique_integer([:positive])}"

    for i <- 1..n do
      assert {:ok, _} = DurableLog.append_durable(stream, "evt_#{i}", %{"i" => i})
    end

    stream
  end

  test "recent/2 returns events that are really in the durable store" do
    stream = populated_stream(3)

    events = EventLog.recent(stream, 10)
    assert length(events) == 3
    assert Enum.map(events, & &1.type) == ["evt_3", "evt_2", "evt_1"]
    assert [%{payload: %{"i" => 3}} | _] = events
  end

  test "recent/2 honours limit while staying newest-first" do
    stream = populated_stream(5)

    assert Enum.map(EventLog.recent(stream, 2), & &1.type) == ["evt_5", "evt_4"]
  end

  test "fetch/2 tags a populated stream :stream_has_events and agrees with recent/2" do
    stream = populated_stream(2)

    assert {:ok, events, %{status: :stream_has_events}} = EventLog.fetch(stream, 10)
    assert events == EventLog.recent(stream, 10)
  end

  test "fetch/2 distinguishes a genuinely empty stream from a broken read" do
    stream = "test:eventlog:read:never:#{System.unique_integer([:positive])}"
    assert {:ok, [], %{status: :empty_stream}} = EventLog.fetch(stream, 10)
    assert EventLog.recent(stream, 10) == []
  end
end
