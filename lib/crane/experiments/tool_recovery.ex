# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.ToolRecovery do
  @moduledoc """
  Experiment module that runs a tool-failure recovery scenario through the job queue and
  reports how the run handled it. It enqueues a job with a fixed sequence of tool calls, a
  recovery budget, and a step limit, using the ReasonAct handler. It reads the job's event log
  and context buffer to summarize failed tool calls, recovered and skipped observations,
  whether a completion event and context snapshot appeared, and whether a budget was tracked.
  It does not execute tools or define recovery behavior; it sets up the run and inspects the
  outcome.
  - run/0 enqueues the job and returns its id with a hint for checking the result.
  - result/1 returns an analysis map and filtered observations for a job id.
  - The recovery budget keys are retries, replannings, and escalations.
  """

  alias Crane.{JobQueue, EventLog, ContextBuffer}
  @bad_add_params %{"x" => 1, "y" => 2}

  @recovery_sequence [
    {"echo", %{"msg" => "start"}},
    {"flaky", %{"fail_times" => 1}},
    {"add", @bad_add_params},
    {"add", %{"a" => 5, "b" => 5}},
    {"echo", %{"msg" => "done"}}
  ]

  def run do
    {:ok, job_id} =
      JobQueue.enqueue(
        "tool_recovery",
        %{
          finish_at: 5,
          recovery_budget: %{retries: 3, replannings: 1, escalations: 1},
          tool_sequence: @recovery_sequence
        },
        handler: Crane.Jobs.ReasonAct,
        max_steps: 20
      )

    %{
      job_id: job_id,
      description: "ReAct loop: flaky(retry→ok) + add(bad params→skip) + 3 successes",
      check_after_ms: 3000,
      check_with: "GET /experiments/tool_recovery/result?job_id=#{job_id}"
    }
  end

  def result(job_id) do
    events = EventLog.recent("job:#{job_id}", 60)
    context = ContextBuffer.get(job_id)

    types = Enum.map(events, & &1.type)
    tool_results = events |> Enum.filter(&(&1.type == "tool_result"))
    failed_calls = Enum.filter(tool_results, &(not &1.payload["ok"]))

    observations = Enum.filter(context, &(&1.role == "observation"))

    recovered_obs =
      Enum.filter(observations, fn t ->
        case t.content do
          %{recovered: true} -> true
          _ -> false
        end
      end)

    skipped_obs =
      Enum.filter(observations, fn t ->
        case t.content do
          %{recovery: :skipped} -> true
          _ -> false
        end
      end)

    done_event = Enum.find(events, &(&1.type == "done"))

    budget_remaining =
      case done_event do
        nil ->
          nil

        ev ->
          result_str = ev.payload["result"] || ""

          if String.contains?(result_str, "budget_remaining") do
            "see verified.budget_remaining in done payload"
          else
            "unknown"
          end
      end

    %{
      job_id: job_id,
      analysis: %{
        completed: "done" in types,
        failures_encountered: length(failed_calls),
        recovered: length(recovered_obs) > 0,
        schema_skipped: length(skipped_obs) > 0,
        verifier_ran: "context_snapshot" in types,
        budget_tracked: budget_remaining != nil
      },
      context_turns: length(context),
      observations:
        Enum.map(observations, fn t ->
          Map.take(t.content, [:ok, :failure_class, :recovery, :recovered, :budget_remaining])
        end)
    }
  end
end
