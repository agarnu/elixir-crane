# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ReadingSourceVisibilityTest do
  @moduledoc false
  use ExUnit.Case, async: false
  @moduletag :db

  alias Crane.Jobs.RequestReading

  setup do
    RequestReading.reset()
    on_exit(fn -> RequestReading.reset() end)
    :ok
  end

  defp readings(job_id) do
    "job:#{job_id}"
    |> Crane.EventLog.recent(50)
    |> Enum.filter(&(&1.type == "reading"))
  end

  defp await_readings(job_id, timeout_ms \\ 5_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_readings(job_id, deadline, :poll)
  end

  defp await_readings(job_id, deadline, :poll) do
    case readings(job_id) do
      [] ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(25)
          await_readings(job_id, deadline, :poll)
        else
          []
        end

      events ->
        events
    end
  end

  defp await_sentinel(job_id, timeout_ms \\ 5_000) do
    Crane.EventLog.append("job:#{job_id}", "reading_test_sentinel", %{})
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    await_sentinel(job_id, deadline, :poll)
  end

  defp await_sentinel(job_id, deadline, :poll) do
    seen? =
      "job:#{job_id}"
      |> Crane.EventLog.recent(50)
      |> Enum.any?(&(&1.type == "reading_test_sentinel"))

    cond do
      seen? ->
        :ok

      System.monotonic_time(:millisecond) >= deadline ->
        flunk(
          "sentinel never landed — the event store is not working, so this control proves nothing"
        )

      true ->
        Process.sleep(25)
        await_sentinel(job_id, deadline, :poll)
    end
  end

  defp field(event, key) do
    case Map.fetch(event.payload, to_string(key)) do
      {:ok, value} -> value
      :error -> Map.get(event.payload, key)
    end
  end

  defp job_id, do: "readingvis-" <> Integer.to_string(System.unique_integer([:positive]))

  test "a model-answered reading emits source :llm" do
    id = job_id()

    RequestReading.requested("two images: a fox and a heron",
      job_id: id,
      complete_fn: fn _messages ->
        {:ok, ~s({"deliverables":[{"what":"a fox"},{"what":"a heron"}],"count":2})}
      end
    )

    assert [event | _] = await_readings(id)
    assert to_string(field(event, :source)) == "llm"
    assert to_string(field(event, :purpose)) == "request_reading"
    assert field(event, :cached) in [false, "false"]
  end

  test "the degraded path is visible: no backend emits source :regex" do
    id = job_id()

    reading =
      RequestReading.requested("two images: a fox and a heron",
        job_id: id,
        complete_fn: fn _messages ->
          {:error, {:execution, "blocked by VendorBudget circuit breaker (:expired)"}}
        end
      )

    assert [event | _] = await_readings(id)

    assert to_string(field(event, :source)) in ["regex", "none"],
           "a reading that fell back must say so; got #{inspect(field(event, :source))}"

    assert to_string(field(event, :computed_via)) == "fallback"
    assert is_map(reading)
  end

  test "a cache hit reports the cached answer's real provenance, not :cache" do
    id_first = job_id()
    id_second = job_id()
    text = "two images: a fox and a heron"

    RequestReading.requested(text,
      job_id: id_first,
      complete_fn: fn _ -> {:error, :no_backend} end
    )

    RequestReading.requested(text,
      job_id: id_second,
      complete_fn: fn _ -> {:error, :no_backend} end
    )

    assert [event | _] = await_readings(id_second)

    assert field(event, :cached) in [true, "true"]
    refute to_string(field(event, :source)) == "cache"
    assert to_string(field(event, :source)) in ["regex", "none"]
  end

  test "control: without a job_id nothing is emitted, and the reading still works" do
    id = job_id()

    reading =
      RequestReading.requested("two images: a fox and a heron",
        complete_fn: fn _ ->
          {:ok, ~s({"deliverables":[{"what":"a fox"},{"what":"a heron"}],"count":2})}
        end
      )

    await_sentinel(id)
    assert readings(id) == []
    assert reading.count == 2
  end
end
