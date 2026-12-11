# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.LoopTermination do
  @moduledoc """
  Experiment module that checks whether the step budget halts a job whose handler never
  finishes on its own. It owns the experiment setup and the result summary, while enforcement
  is left to StepBudget and the job queue.
  - run/0 enqueues the job with a max_steps limit of 5 and returns its id, the budget, and
    instructions for fetching the result.
  - result/1 returns recent events for the job, the budget status after the run, and boolean
    analysis flags for budget halt, errors, restarts, and budget cleanup.
  """

  alias Crane.{JobQueue, StepBudget, EventLog}

  @budget 5

  def run do
    {:ok, job_id} =
      JobQueue.enqueue("loop_termination", %{},
        handler: Crane.Jobs.Infinite,
        max_steps: @budget
      )

    %{
      job_id: job_id,
      budget: @budget,
      description: "Worker loops forever; StepBudget fires at step #{@budget} and halts it",
      check_after_ms: 2000,
      check_with: "GET /experiments/loop_termination/result?job_id=#{job_id}"
    }
  end

  def result(job_id) do
    events = EventLog.recent("job:#{job_id}", 20)
    budget = StepBudget.status(job_id)
    types = Enum.map(events, & &1.type)

    budget_after =
      case budget do
        {:error, reason} -> %{error: inspect(reason)}
        map -> map
      end

    %{
      job_id: job_id,
      events: events,
      budget_after: budget_after,
      analysis: %{
        halted_by_budget: "exceeded" in types,
        no_crash: "error" not in types,
        not_restarted: Enum.count(types, &(&1 == "started")) == 1,
        budget_cleaned_up: match?({:error, :not_registered}, budget)
      }
    }
  end
end

defmodule Crane.Jobs.Infinite do
  @moduledoc false

  def handle_step(_job_id, payload) do
    :timer.sleep(100)
    {:continue, payload}
  end
end
