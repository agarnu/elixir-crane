# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ContextBufferReadAfterPushTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer

  setup do
    job = "job-ctxbuf-order-#{System.unique_integer([:positive])}"
    on_exit(fn -> ContextBuffer.clear(job) end)
    {:ok, job: job}
  end

  test "get/1 sees a turn the same process pushed, even with the cast still queued", %{job: job} do
    :sys.suspend(ContextBuffer)

    task =
      Task.async(fn ->
        ContextBuffer.push(job, "observation", %{ok: true, value: "the turn"}, %{
          step: 1,
          tool_name: "probe",
          failure_class: nil,
          recovered: false
        })

        ContextBuffer.get(job)
      end)

    Process.sleep(50)
    :sys.resume(ContextBuffer)

    turns = Task.await(task, 5_000)

    assert [%{role: "observation", content: %{ok: true, value: "the turn"}}] = turns,
           "get/1 returned #{inspect(length(turns))} turns — the ETS read raced the caller's own push"
  end

  test "the same guarantee holds for a push already drained (no regression)", %{job: job} do
    ContextBuffer.push(job, "observation", %{ok: true, value: "first"}, %{
      step: 1,
      tool_name: "probe",
      failure_class: nil,
      recovered: false
    })

    _ = ContextBuffer.get_job_meta(job)

    assert [%{content: %{value: "first"}}] = ContextBuffer.get(job)
  end

  test "turns stay in chronological order across a suspended burst", %{job: job} do
    :sys.suspend(ContextBuffer)

    task =
      Task.async(fn ->
        for i <- 1..5 do
          ContextBuffer.push(job, "observation", %{ok: true, value: i}, %{
            step: i,
            tool_name: "probe",
            failure_class: nil,
            recovered: false
          })
        end

        ContextBuffer.get(job)
      end)

    Process.sleep(50)
    :sys.resume(ContextBuffer)

    turns = Task.await(task, 5_000)

    assert Enum.map(turns, & &1.content.value) == [1, 2, 3, 4, 5]
  end
end
