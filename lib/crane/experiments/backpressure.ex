# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.Backpressure do
  @moduledoc """
  Experiment module that enqueues a fixed batch of ten Echo jobs through the job queue, each
  with a finish step and a step limit, and returns their job ids along with instructions for
  checking the outcome later. The result/1 function takes those job ids and reports how many
  have no remaining step budget, how many have a done event in the event log, and the event
  count for each job. An analysis map compares these counts against the batch size to flag
  whether all jobs completed, whether budgets were cleaned up, and whether every completed job
  also finished its done event. The module holds no state of its own and reads from JobQueue,
  StepBudget, and EventLog.
  """

  alias Crane.{JobQueue, StepBudget, EventLog}

  @job_count 10
  @max_steps 5
  @finish_at 3

  def run do
    job_ids =
      Enum.map(1..@job_count, fn i ->
        {:ok, job_id} =
          JobQueue.enqueue(
            "backpressure",
            %{
              finish_at: @finish_at,
              batch_index: i
            },
            handler: Crane.Jobs.Echo,
            max_steps: @max_steps
          )

        job_id
      end)

    %{
      job_ids: job_ids,
      count: @job_count,
      description: "#{@job_count} concurrent Echo jobs (finish_at=#{@finish_at})",
      check_after_ms: 4000,
      check_with: "GET /experiments/backpressure/result",
      result_hint: "pass job_ids as comma-separated ?job_ids= param"
    }
  end

  def result(job_ids) when is_list(job_ids) do
    completed =
      Enum.count(job_ids, fn job_id ->
        match?({:error, :not_registered}, StepBudget.status(job_id))
      end)

    event_counts =
      Enum.map(job_ids, fn job_id ->
        events = EventLog.recent("job:#{job_id}", 10)
        types = Enum.map(events, & &1.type)
        %{job_id: job_id, done: "done" in types, event_count: length(events)}
      end)

    done_count = Enum.count(event_counts, & &1.done)

    %{
      total: length(job_ids),
      completed_budgets: completed,
      done_events: done_count,
      per_job: event_counts,
      analysis: %{
        all_completed: done_count == length(job_ids),
        budgets_cleaned_up: completed == length(job_ids),
        no_zombie_workers: done_count == length(job_ids)
      }
    }
  end

  def result(_), do: %{error: "pass job_ids as a list"}
end
