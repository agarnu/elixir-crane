# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.ReasonAct do
  @moduledoc """
  Runs one step of a tool-using reasoning loop for a job. Each call normalizes the payload
  (step, finish_at, recovery_budget, tool_sequence), selects the tool at the cycled position
  in the sequence, records a thought and an observation in the job's ContextBuffer, and
  invokes the tool through ToolRunner. Execution and timeout failures are retried while the
  retries budget lasts, loop failures halt the job, and other failure classes are recorded as
  skipped. Once the step passes finish_at, it verifies the run from recorded observations and
  returns a done result; otherwise it returns a continue result with the updated budget.
  - handle_step/2 takes a job id and a raw payload and returns {:done, map} or {:continue,
    payload}
  - recovery_budget keys are retries (default 3), replannings and escalations (default 1);
    only retries is decremented here
  - tool_sequence defaults to a fixed list of echo, add, and sleep calls
  """

  alias Crane.{ContextBuffer, ToolRunner}

  @default_budget %{retries: 3, replannings: 1, escalations: 1}

  @default_sequence [
    {"echo", %{"msg" => "step ping"}},
    {"add", %{"a" => 1, "b" => 2}},
    {"sleep", %{"ms" => 50}},
    {"echo", %{"msg" => "halfway checkpoint"}},
    {"add", %{"a" => 10, "b" => 20}},
    {"sleep", %{"ms" => 25}}
  ]

  def handle_step(job_id, raw_payload) do
    payload = normalize_payload(raw_payload)

    step = payload.step
    finish_at = payload.finish_at
    budget = payload.recovery_budget
    sequence = payload.tool_sequence

    if step > finish_at do
      verified = verify_completion(job_id, step, budget)
      ContextBuffer.snapshot(job_id)

      {:done,
       %{job_id: job_id, steps: step, turns: ContextBuffer.size(job_id), verified: verified}}
    else
      idx = rem(step - 1, length(sequence))
      {tool_name, tool_params} = Enum.at(sequence, idx)

      ContextBuffer.push(
        job_id,
        "thought",
        "step #{step}/#{finish_at}: calling #{tool_name} | " <>
          "retries=#{budget.retries} replannings=#{budget.replannings} escalations=#{budget.escalations}",
        %{step: step, tool_name: tool_name, failure_class: nil, recovered: false}
      )

      {observation, new_budget, halt?} =
        act_with_recovery(job_id, tool_name, tool_params, budget)

      obs_meta = %{
        step: step,
        tool_name: tool_name,
        failure_class: Map.get(observation, :failure_class),
        recovered: Map.get(observation, :recovered, false)
      }

      ContextBuffer.push(
        job_id,
        "observation",
        observation,
        Crane.Jobs.NumberProvenance.tag(obs_meta, tool_name)
      )

      if halt? do
        ContextBuffer.snapshot(job_id)
        halt_reason = Map.get(observation, :halt_reason, :budget_exhausted)
        {:done, %{job_id: job_id, halted: true, reason: halt_reason, steps: step}}
      else
        {:continue, %{payload | recovery_budget: new_budget}}
      end
    end
  end

  defp act_with_recovery(job_id, tool_name, tool_params, budget) do
    case ToolRunner.call(job_id, tool_name, tool_params) do
      {:ok, value} ->
        {%{ok: true, value: value, budget_remaining: budget}, budget, false}

      {:error, :loop, reason} ->
        obs = %{
          ok: false,
          failure_class: :loop,
          error: reason,
          recovery: :halted,
          halt_reason: :loop_failure,
          budget_remaining: budget
        }

        {obs, budget, true}

      {:error, fc, reason} when fc in [:execution, :timeout] ->
        attempt_retry(job_id, tool_name, tool_params, fc, reason, budget)

      {:error, fc, reason} ->
        {%{
           ok: false,
           failure_class: fc,
           error: reason,
           recovery: :skipped,
           budget_remaining: budget
         }, budget, false}
    end
  end

  defp attempt_retry(job_id, tool_name, tool_params, fc, reason, budget) do
    if budget.retries > 0 do
      new_budget = %{budget | retries: budget.retries - 1}

      case ToolRunner.call(job_id, tool_name, tool_params) do
        {:ok, value} ->
          obs = %{
            ok: true,
            value: value,
            recovered: true,
            recovery: :retry,
            budget_remaining: new_budget
          }

          {obs, new_budget, false}

        {:error, fc2, reason2} ->
          obs = %{
            ok: false,
            failure_class: fc2,
            error: reason2,
            recovery: :retry_failed,
            budget_remaining: new_budget
          }

          {obs, new_budget, false}
      end
    else
      obs = %{
        ok: false,
        failure_class: fc,
        error: reason,
        recovery: :budget_exhausted,
        halt_reason: :budget_exhausted,
        budget_remaining: budget
      }

      {obs, budget, true}
    end
  end

  defp verify_completion(job_id, steps_run, budget) do
    turns = ContextBuffer.get(job_id)
    observations = Enum.filter(turns, &(&1.role == "observation"))

    fail_count =
      Enum.count(observations, fn t ->
        case t.content do
          %{ok: false} -> true
          _ -> false
        end
      end)

    %{
      ok: length(observations) > 0,
      steps_run: steps_run - 1,
      observations: length(observations),
      failures_observed: fail_count,
      budget_remaining: budget
    }
  end

  defp normalize_payload(p) do
    %{
      step: Map.get(p, :step, Map.get(p, "step", 0)),
      finish_at: Map.get(p, :finish_at, Map.get(p, "finish_at", 6)),
      recovery_budget:
        normalize_budget(
          Map.get(p, :recovery_budget, Map.get(p, "recovery_budget", @default_budget))
        ),
      tool_sequence:
        normalize_sequence(Map.get(p, :tool_sequence, Map.get(p, "tool_sequence", nil)))
    }
  end

  defp normalize_budget(%{"retries" => r, "replannings" => pl} = m) do
    %{retries: r, replannings: pl, escalations: Map.get(m, "escalations", 1)}
  end

  defp normalize_budget(%{retries: _, replannings: _} = b) do
    Map.put_new(b, :escalations, 1)
  end

  defp normalize_budget(_), do: @default_budget

  defp normalize_sequence(nil), do: @default_sequence
  defp normalize_sequence([{_, _} | _] = seq), do: seq

  defp normalize_sequence([[_tool, _params] | _] = list) when is_list(list) do
    Enum.map(list, fn [t, p] -> {t, p} end)
  end

  defp normalize_sequence(_), do: @default_sequence
end
