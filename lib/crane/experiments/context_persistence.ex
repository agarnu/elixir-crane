# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.ContextPersistence do
  @moduledoc """
  Experiment harness that runs one reason-and-act job and checks whether its context and event
  records are persisted. run/0 enqueues a reason_act job with a fixed finish step and returns
  a description of the expected results, including how many context turns each step should
  write and when to check. result/1 reads the job's context buffer and recent event log, then
  reports the turn count, a sample of the first context entries, and boolean checks on turn
  count, snapshot logging, and tool call and tool result counts. The job itself is executed by
  its handler; this module only sets it up and measures what it left behind.
  - run/0 enqueues the "reason_act" job with finish_at 6 and max_steps 11.
  - result/1 takes a job id and returns context turns, a four-entry context sample, and the
    event count.
  - The analysis map reports turns_match_expected, snapshot_logged, tool_calls_logged,
    tool_results_logged, and context_outlives_job.
  """

  alias Crane.{JobQueue, ContextBuffer, EventLog}

  @finish_at 6

  def run do
    {:ok, job_id} =
      JobQueue.enqueue("reason_act", %{finish_at: @finish_at},
        handler: Crane.Jobs.ReasonAct,
        max_steps: @finish_at + 5
      )

    %{
      job_id: job_id,
      expected_turns: @finish_at * 2,
      description: "ReasonAct job runs #{@finish_at} steps; each step writes 2 context turns",
      check_after_ms: 3000,
      check_with: "GET /experiments/context_persistence/result?job_id=#{job_id}"
    }
  end

  def result(job_id) do
    context = ContextBuffer.get(job_id)
    events = EventLog.recent("job:#{job_id}", 50)
    types = Enum.map(events, & &1.type)

    tool_calls = Enum.count(types, &(&1 == "tool_call"))
    tool_results = Enum.count(types, &(&1 == "tool_result"))
    has_snapshot = "context_snapshot" in types

    %{
      job_id: job_id,
      context_turns: length(context),
      context_sample: Enum.take(context, 4),
      events_count: length(events),
      analysis: %{
        turns_match_expected: length(context) == @finish_at * 2,
        snapshot_logged: has_snapshot,
        tool_calls_logged: tool_calls == @finish_at,
        tool_results_logged: tool_results == @finish_at,
        context_outlives_job: length(context) > 0
      }
    }
  end
end
