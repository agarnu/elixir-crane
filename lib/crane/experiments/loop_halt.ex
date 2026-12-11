# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.LoopHalt do
  @moduledoc """
  Experiment that checks how the reasoning loop halts when a tool step fails. It defines a
  three-step tool sequence (echo, a failing loop_fail step, then an echo that should not run)
  and enqueues it as a job on the reasoning-and-act handler with a recovery budget. It also
  reads the job's event log and context buffer to report whether the loop halted, the halt
  reason, the number of observations, whether the budget was left unchanged, and whether a
  context snapshot was written.
  - run/0 enqueues the job and returns its id, a description, and a hint for checking the
    result
  - result/1 gathers events and context for a job and returns the analysis map, halt info, and
    observations
  """

  alias Crane.{JobQueue, EventLog, ContextBuffer}

  @loop_sequence [
    {"echo", %{"msg" => "start"}},
    {"loop_fail", %{"reason" => "simulated loop failure at step 2"}},
    {"echo", %{"msg" => "should not reach here"}}
  ]

  def run do
    {:ok, job_id} =
      JobQueue.enqueue(
        "loop_halt",
        %{
          finish_at: 3,
          recovery_budget: %{retries: 3, replannings: 1, escalations: 1},
          tool_sequence: @loop_sequence
        },
        handler: Crane.Jobs.ReasonAct,
        max_steps: 20
      )

    %{
      job_id: job_id,
      description: "ReAct loop: echo(ok) → loop_fail(:loop→halt) → echo(unreached)",
      check_after_ms: 2000,
      check_with: "GET /experiments/loop_halt/result?job_id=#{job_id}"
    }
  end

  def result(job_id) do
    events = EventLog.recent("job:#{job_id}", 30)
    context = ContextBuffer.get(job_id)

    types = Enum.map(events, & &1.type)
    observations = Enum.filter(context, &(&1.role == "observation"))

    done_event = Enum.find(events, &(&1.type == "done"))

    halt_info =
      case done_event do
        nil ->
          %{found: false}

        ev ->
          %{
            found: true,
            halted: get_in(ev.payload, ["result", "halted"]),
            halt_reason: get_in(ev.payload, ["result", "reason"])
          }
      end

    loop_obs =
      Enum.find(observations, fn t ->
        case t.content do
          %{failure_class: :loop} -> true
          _ -> false
        end
      end)

    budget_unchanged =
      case loop_obs do
        nil ->
          false

        obs ->
          case obs.content do
            %{budget_remaining: %{retries: 3, replannings: 1, escalations: 1}} -> true
            _ -> false
          end
      end

    %{
      job_id: job_id,
      analysis: %{
        halted_on_loop: halt_info[:halted] == true,
        halt_reason_correct: halt_info[:halt_reason] == "loop_failure",
        observations_count: length(observations),
        unreachable_skipped: length(observations) < 3,
        budget_not_decremented: budget_unchanged,
        snapshot_written: "context_snapshot" in types
      },
      halt_info: halt_info,
      observations:
        Enum.map(observations, fn t ->
          Map.take(t.content, [:ok, :failure_class, :recovery, :halt_reason, :budget_remaining])
        end)
    }
  end
end
