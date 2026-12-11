# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.CrashRecovery do
  @moduledoc """
  Experiment helper for exercising crash recovery in the job system. run/0 enqueues a
  crash_recovery job with the handler Crane.Jobs.Crasher, configured to crash at step 2,
  finish at step 5, and run for at most 15 steps, then returns the job id, a description, and
  a suggested check. result/1 reads up to 20 recent events from the job's event log stream and
  reports whether an error occurred, whether the job started more than once, whether it
  reached done, and how many errors were logged. This module does not restart or supervise
  anything itself; the restart is only described in the run output and observed through the
  event log.
  - run/0: enqueues the crash test job and returns its id and check hint
  - result/1: summarizes the job's recent events
  - analysis keys: crashed, restarted, completed, crash_count
  """

  alias Crane.{JobQueue, EventLog}

  def run do
    {:ok, job_id} =
      JobQueue.enqueue(
        "crash_recovery",
        %{
          crash_at: 2,
          finish_at: 5
        },
        handler: Crane.Jobs.Crasher,
        max_steps: 15
      )

    %{
      job_id: job_id,
      description: "Worker will crash at step 2 and be restarted by DynamicSupervisor",
      check_after_ms: 3000,
      check_with: "GET /experiments/crash_recovery/result?job_id=#{job_id}"
    }
  end

  def result(job_id) do
    events = EventLog.recent("job:#{job_id}", 20)
    types = Enum.map(events, & &1.type)

    %{
      job_id: job_id,
      events: events,
      analysis: %{
        crashed: "error" in types,
        restarted: Enum.count(types, &(&1 == "started")) > 1,
        completed: "done" in types,
        crash_count: Enum.count(types, &(&1 == "error"))
      }
    }
  end
end
