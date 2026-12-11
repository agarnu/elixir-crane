# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.ReflexionLoop do
  @moduledoc """
  Runs a grade-and-retry loop around delegation. Each attempt delegates the goal through the
  delegate tool, scores the artifact with the evaluate tool against the given eval_domain, and
  folds the evaluator's assessment and suggestions into the next goal until the score reaches
  the threshold or attempts run out. It keeps the best-scoring attempt and returns it when
  attempts are exhausted. Each attempt appends a reflexion_lesson event to the job's event
  log, and exhausted runs are also passed to a trajectory bridge, with a warning logged if
  that bridge fails. The manifest declares a spend lock when max_attempts exceeds the default.
  - execute/1 validates that goal and eval_domain are non-empty strings, then starts the
    attempt cycle.
  - Optional params: capability, actor_id, max_attempts (default 3), score_threshold (default
    0.7).
  - The delegate, evaluate, event log, and trajectory bridge functions can be replaced through
    :crane application env keys prefixed reflexion_loop_.
  """
  @behaviour Crane.Tool

  alias Crane.{Tools.Delegate, Tools.Evaluate, EventLog, TrajectoryExtractor}
  require Logger

  @default_max_attempts 3
  @default_score_threshold 0.7

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:delegation, :llm_routed, :registry_read, :eventlog_append],
      key: ["goal"],
      locks: [
        [
          when: %{"max_attempts" => {:gt, @default_max_attempts}},
          reach: [:spend_amplifier],
          key: ["max_attempts"],
          note:
            "max_attempts is caller-supplied with no upper clamp, and each attempt is a full " <>
              "delegate sub-job plus an evaluate LLM call, so a large value is an unbounded " <>
              "spend amplifier. At or below the default the loop is ordinary bounded " <>
              "delegation; above it, the caller must show a mandate."
        ],
        [
          when: %{"image" => :any},
          reach: [:filesystem_read, :vendor_egress, :network_egress],
          key: ["image"],
          note:
            "inherited from Crane.Tools.Evaluate's image lock; reflexion_loop passes no " <>
              "'image' param, so no invocation of this tool can match it"
        ]
      ]
    )
  end

  @impl true
  def describe do
    %{
      name: "reflexion_loop",
      capabilities: ["reflexion", "grade-and-retry", "self-correction"],
      description:
        "Attempt a goal via delegation, evaluate the result, and retry with the " <>
          "evaluator's feedback folded in until the score clears a threshold or attempts run out. " <>
          "Use for tasks that benefit from a grade-and-retry cycle rather than a single attempt.",
      params: [
        %{
          name: "goal",
          type: "string",
          required: true,
          description: "the task goal to accomplish",
          default: nil
        },
        %{
          name: "eval_domain",
          type: "string",
          required: true,
          description:
            "evaluation domain/capability to route the evaluator on (e.g. 'code-review')",
          default: nil
        },
        %{
          name: "capability",
          type: "string",
          required: false,
          description:
            "desired capability to route the attemptor to (same semantics as delegate)",
          default: nil
        },
        %{
          name: "actor_id",
          type: "string",
          required: false,
          description: "specific actor ID to delegate the attempt to (bypasses routing)",
          default: nil
        },
        %{
          name: "max_attempts",
          type: "integer",
          required: false,
          description: "max attempt/retry cycles (default #{@default_max_attempts})",
          default: nil
        },
        %{
          name: "score_threshold",
          type: "float",
          required: false,
          description:
            "score (0.0-1.0) at or above which an attempt counts as success (default #{@default_score_threshold})",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "goal" => goal, "eval_domain" => eval_domain} = params)
      when is_binary(goal) and is_binary(eval_domain) do
    if String.trim(goal) == "" or String.trim(eval_domain) == "" do
      {:error, :schema, "goal and eval_domain cannot be empty"}
    else
      capability = Map.get(params, "capability")
      actor_id = Map.get(params, "actor_id")
      max_attempts = Map.get(params, "max_attempts") || @default_max_attempts
      score_threshold = Map.get(params, "score_threshold") || @default_score_threshold

      run(job_id, goal, capability, actor_id, eval_domain, max_attempts, score_threshold)
    end
  end

  def execute(%{"goal" => _, "eval_domain" => _}),
    do: {:error, :schema, "missing '__job_id__' (injected by ToolRunner)"}

  def execute(_),
    do: {:error, :schema, "missing required params 'goal' and 'eval_domain'"}

  defp run(job_id, base_goal, capability, actor_id, eval_domain, max_attempts, score_threshold) do
    attempt_cycle(
      job_id,
      base_goal,
      capability,
      actor_id,
      eval_domain,
      max_attempts,
      score_threshold,
      1,
      base_goal,
      nil
    )
  end

  defp attempt_cycle(
         job_id,
         base_goal,
         capability,
         actor_id,
         eval_domain,
         max_attempts,
         score_threshold,
         attempt_number,
         current_goal,
         best
       ) do
    result = run_one_attempt(job_id, current_goal, capability, actor_id, eval_domain)
    best2 = pick_best(best, result)

    outcome =
      cond do
        real_score?(result) and result.score >= score_threshold -> :success
        attempt_number >= max_attempts -> :exhausted
        true -> :retrying
      end

    log_lesson(
      job_id,
      result,
      capability,
      actor_id,
      eval_domain,
      attempt_number,
      current_goal,
      outcome
    )

    case outcome do
      :success ->
        {:ok, success_payload(result, attempt_number)}

      :exhausted ->
        {:ok, exhausted_payload(best2, attempt_number)}

      :retrying ->
        next_goal = feedback_goal(base_goal, result)

        attempt_cycle(
          job_id,
          base_goal,
          capability,
          actor_id,
          eval_domain,
          max_attempts,
          score_threshold,
          attempt_number + 1,
          next_goal,
          best2
        )
    end
  end

  defp run_one_attempt(job_id, goal, capability, actor_id, eval_domain) do
    delegate_params =
      %{"__job_id__" => job_id, "goal" => goal}
      |> maybe_put("capability", capability)
      |> maybe_put("actor_id", actor_id)

    case delegate_fn().(delegate_params) do
      {:ok, delegate_result} ->
        artifact = artifact_string(delegate_result)
        eval_params = %{"__job_id__" => job_id, "artifact" => artifact, "domain" => eval_domain}

        case evaluate_fn().(eval_params) do
          {:ok, evaluation} ->
            %{
              artifact: artifact,
              score: evaluation.score,
              evaluator_id: evaluation.evaluator_id,
              assessment: evaluation.assessment,
              suggestions: evaluation.suggestions,
              error: nil
            }

          {:error, _class, reason} ->
            %{
              artifact: artifact,
              score: nil,
              evaluator_id: nil,
              assessment: "evaluation failed: #{inspect(reason)}",
              suggestions: "",
              error: :evaluate_failed
            }
        end

      {:error, _class, reason} ->
        %{
          artifact: nil,
          score: nil,
          evaluator_id: nil,
          assessment: "delegation failed: #{inspect(reason)}",
          suggestions: "",
          error: :delegate_failed
        }
    end
  end

  defp feedback_goal(base_goal, %{
         error: nil,
         score: score,
         assessment: assessment,
         suggestions: suggestions
       }) do
    "#{base_goal}\n\nPrevious attempt scored #{Float.round(score * 1.0, 2)}. " <>
      "Feedback: #{assessment}. Suggestions: #{blank_to(suggestions, "none")}. " <>
      "Try again incorporating this feedback."
  end

  defp feedback_goal(base_goal, %{assessment: assessment}) do
    "#{base_goal}\n\nPrevious attempt did not produce a scored result (#{assessment}). Try again."
  end

  defp blank_to(nil, fallback), do: fallback
  defp blank_to("", fallback), do: fallback
  defp blank_to(v, _fallback), do: v

  defp real_score?(%{score: score}), do: is_number(score)

  defp pick_best(nil, result), do: result

  defp pick_best(best, result) do
    cond do
      real_score?(result) and not real_score?(best) -> result
      real_score?(result) and real_score?(best) and result.score >= best.score -> result
      true -> best
    end
  end

  defp success_payload(result, attempt_number) do
    %{
      artifact: result.artifact,
      score: result.score,
      evaluator_id: result.evaluator_id,
      assessment: result.assessment,
      suggestions: result.suggestions,
      attempts: attempt_number,
      exhausted: false,
      verified_at: now_iso8601()
    }
  end

  defp exhausted_payload(nil, attempt_number) do
    %{
      artifact: nil,
      score: nil,
      evaluator_id: nil,
      assessment: "no attempt completed",
      suggestions: "",
      attempts: attempt_number,
      exhausted: true,
      verified_at: now_iso8601()
    }
  end

  defp exhausted_payload(best, attempt_number) do
    %{
      artifact: best.artifact,
      score: best.score,
      evaluator_id: best.evaluator_id,
      assessment: best.assessment,
      suggestions: best.suggestions,
      attempts: attempt_number,
      exhausted: true,
      verified_at: now_iso8601()
    }
  end

  defp now_iso8601, do: DateTime.utc_now() |> DateTime.to_iso8601()

  defp log_lesson(
         job_id,
         result,
         capability,
         actor_id,
         eval_domain,
         attempt_number,
         goal,
         outcome
       ) do
    payload = %{
      actor_id: actor_id || capability || "generic",
      evaluator_id: result.evaluator_id,
      eval_domain: eval_domain,
      attempt_number: attempt_number,
      score: result.score,
      assessment: result.assessment,
      suggestions: result.suggestions,
      goal: String.slice(goal, 0, 300),
      outcome: outcome
    }

    event_log_fn().("job:#{job_id}", "reflexion_lesson", payload)

    if outcome == :exhausted do
      case trajectory_bridge_fn().(job_id, payload) do
        {:ok, _principle} ->
          :ok

        {:error, reason} ->
          Logger.warning(
            "[reflexion_loop] trajectory bridge failed for #{job_id}: #{inspect(reason)}"
          )
      end
    end

    :ok
  end

  defp artifact_string(%{result: result}), do: stringify(result)
  defp artifact_string(other), do: stringify(other)

  defp stringify(v) when is_binary(v), do: v

  defp stringify(v) when is_map(v) do
    case Jason.encode(v) do
      {:ok, json} -> json
      _ -> inspect(v)
    end
  end

  defp stringify(v), do: inspect(v)

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, ""), do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp delegate_fn,
    do: Application.get_env(:crane, :reflexion_loop_delegate_fn, &Delegate.execute/1)

  defp evaluate_fn,
    do: Application.get_env(:crane, :reflexion_loop_evaluate_fn, &Evaluate.execute/1)

  defp event_log_fn,
    do: Application.get_env(:crane, :reflexion_loop_event_log_fn, &EventLog.append/3)

  defp trajectory_bridge_fn,
    do:
      Application.get_env(
        :crane,
        :reflexion_loop_trajectory_bridge_fn,
        &TrajectoryExtractor.append_from_reflexion/2
      )
end
