# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.DiscoverSubGoal do
  @moduledoc """
  Exposes the discover_sub_goal tool, which lets a worker propose a new sub-goal for the
  orchestrator plan it was dispatched from. It checks that the call came through the tool loop
  and that the job carries orchestrator_initiative and orchestrator_sub_goal metadata, then
  passes a validated spec to Crane.Orchestrator.Engine.discover/4. Verdicts and plan changes
  belong to the engine; this module validates input and shapes the result. The manifest
  declares plan_mutation reach so that switching discovery mode cannot widen the tool's reach.
  - execute/1 requires __job_id__, goal and rationale, and refuses jobs outside an
    orchestrated plan.
  - depends_on, capability and priority are forwarded only when they have the expected type.
  - Observe mode returns the engine verdict and discovery counts without mutating the plan.
  - Enact mode returns the created sub-goal's id, goal, dependencies, origin and status.
  """
  @behaviour Crane.Tool

  @impl true
  def manifest do
    Crane.Tool.Manifest.new(
      reach: [:plan_mutation],
      key: ["goal"],
      note:
        "Inert while :discover_mode is :observe; under :enact every call is a live plan-graph " <>
          "mutation. The manifest declares the reach the tool has under :enact, so switching " <>
          "the mode cannot silently widen channel reach as a side effect."
    )
  end

  alias Crane.ContextBuffer
  alias Crane.Orchestrator.Engine
  require Logger

  @impl true
  def describe do
    %{
      name: "discover_sub_goal",
      capabilities: ["plan-sub-goal-proposal", "orchestrator-plan-growth", "gap-detection"],
      description:
        "Propose a new sub-goal to be added to the current orchestrator plan. " <>
          "Use this when your task exposes work the plan doesn't contain. " <>
          "Only works inside an orchestrated plan (has orchestrator_initiative/orchestrator_sub_goal). " <>
          "Constraints are inherited from your own sub-goal (never loosened). " <>
          "In observe mode, returns the verdict without mutating the plan.",
      params: [
        %{
          name: "goal",
          type: "string",
          required: true,
          description: "the goal for the new sub-goal (natural language)",
          default: nil
        },
        %{
          name: "rationale",
          type: "string",
          required: true,
          description: "why this sub-goal is needed — what work the plan is missing",
          default: nil
        },
        %{
          name: "depends_on",
          type: "array",
          required: false,
          description:
            "list of existing sub-goal IDs this new node depends on (default: your own sub-goal ID)",
          default: nil
        },
        %{
          name: "capability",
          type: "string",
          required: false,
          description: "routing hint for the new sub-goal (e.g. 'code-review')",
          default: nil
        },
        %{
          name: "priority",
          type: "integer",
          required: false,
          description: "priority 1-10 (default 5, higher = dispatched first)",
          default: nil
        }
      ]
    }
  end

  @impl true
  def execute(%{"__job_id__" => job_id, "goal" => goal, "rationale" => rationale} = params)
      when is_binary(goal) and goal != "" and is_binary(rationale) and rationale != "" do
    meta = ContextBuffer.get_job_meta(job_id)
    initiative = Map.get(meta, :orchestrator_initiative)
    sub_goal = Map.get(meta, :orchestrator_sub_goal)

    if is_nil(initiative) or is_nil(sub_goal) do
      {:error,
       "not in an orchestrated plan — discover_sub_goal is only available " <>
         "to workers dispatched from an orchestrator plan (orchestrator_initiative " <>
         "and orchestrator_sub_goal are both nil on this job)"}
    else
      spec = %{
        "goal" => goal,
        "rationale" => rationale
      }

      spec =
        case Map.get(params, "depends_on") do
          nil -> spec
          deps when is_list(deps) -> Map.put(spec, "depends_on", deps)
          _ -> spec
        end

      spec =
        case Map.get(params, "capability") do
          nil -> spec
          cap when is_binary(cap) -> Map.put(spec, "capability", cap)
          _ -> spec
        end

      spec =
        case Map.get(params, "priority") do
          nil -> spec
          pri when is_integer(pri) -> Map.put(spec, "priority", pri)
          _ -> spec
        end

      case Engine.discover(initiative, sub_goal, spec, job_id: job_id, requested_by: sub_goal) do
        {:ok, :observed, verdict} ->
          {:ok,
           %{
             mode: "observe",
             verdict: verdict["verdict"],
             discovery_id: verdict["discovery_id"],
             discovery_count: verdict["discovery_count"],
             max_discoveries: verdict["max_discoveries"],
             note:
               "observe mode — plan was NOT mutated; this is the verdict " <>
                 "the engine would have given in enact mode"
           }}

        {:ok, sub_goal_struct} ->
          {:ok,
           %{
             mode: "enact",
             sub_goal_id: sub_goal_struct.id,
             goal: sub_goal_struct.goal,
             depends_on: sub_goal_struct.depends_on,
             origin: Atom.to_string(sub_goal_struct.origin),
             status: Atom.to_string(sub_goal_struct.status)
           }}

        {:error, reason} ->
          {:error, "discover refused: #{reason}"}
      end
    end
  end

  def execute(%{"goal" => _, "rationale" => _}),
    do: {:error, "missing '__job_id__' — this tool must be called through the tool loop"}

  def execute(_),
    do: {:error, "missing required params 'goal' and 'rationale'"}
end
