# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.Decompose do
  @moduledoc """
  Turns a goal into a plan: a directed acyclic graph of sub-goals, each run as one worker job.
  It asks a language model for a draft in a constrained JSON shape, validates the sub-goal
  graph (ids, dependencies, cycles, size limits), retries with feedback when validation fails,
  and can draft several candidates and select among them. Each step is recorded as an event on
  the orchestrator stream. A draft is either proposed to the decomposition gate for approval
  or returned directly, and an approved draft is enacted into a Plan. The planner prompt
  describes how the engine handles blocked, partial, and parked sub-goals and what makes a
  sub-goal self-contained.
  - decompose_goal/3 drafts and validates one plan for an initiative
  - decompose_goal_multi/3 drafts several candidates and selects one
  - enact/2 turns an approved draft, or a gate reference, into a Plan
  - parse_draft_response/1 decodes a draft reply into sub-goal specs
  """

  require Logger

  alias Crane.Orchestrator.{Plan, SubGoal, Engine, DecomposeGate}

  @stream "orchestrator:engine"
  @default_max_sub_goals 12

  @llm_opts %{max_tokens: 2000, temperature: 0.2}
  @max_draft_attempts 3
  @role_block_heading "Who does what (the actor's ROLE — a verb; this is not a capability name, never put an actor id in the capability slot):"
  @name_the_gap "If a sub-goal needs a capability NONE of these actors provide (for example a specialist that does not exist yet, or a tool crane does not have), put a NEW, descriptive capability name in its capability slot rather than choosing the nearest listed one: naming what is missing is wanted, and it is recorded as a missing specialist that crane will try to build. Do not drop or merge a step to avoid naming a gap."
  @dag_affordances_version "v1"
  @how_the_plan_runs """
  ## How the plan will run (plan for it)

  Each sub-goal becomes one worker job. The worker sees only that sub-goal's \
  text, its dependencies' results (handed as paths and short summaries) and \
  the list of its siblings. A worker that cannot do its sub-goal does not \
  improvise: it reports blocked and names the capability it lacked, and the \
  engine hands THAT ONE sub-goal to another actor declaring the capability or \
  parks it until the capability exists. A worker that finishes part reports \
  partial and names what remains, and the engine inserts a remainder sub-goal \
  after it. A parked or failed sub-goal blocks only the sub-goals that depend \
  on it; every other branch keeps running. A worker can add sub-goals it \
  discovers. A plan that keeps failing is judged by a reviewer, and only then \
  by a person. So:
  - Give a step whose capability is uncertain or likely missing (a text-recognition \
  engine, a tool crane may not have) its OWN sub-goal with that capability \
  named, as EARLY as its inputs allow: the gap then surfaces in the first \
  round and only that sub-goal parks.
  - Make depends_on minimal and honest: a sub-goal depends only on what it \
  reads. Do not route every later step through the uncertain one; whatever \
  can proceed without it should.
  - Verification or acceptance is its own sub-goal that depends on the \
  artefact it checks. Never fold "iterate until the threshold is met" into a \
  leaf: iteration is the engine's job (remainders, retries, review), not a \
  worker's loop.
  - There is no human in the plan. Never write a step a person would do \
  ("manually review", "ask the user"). If the goal needs an input nobody has, \
  say so in the rationale or name the missing capability; do not plan around \
  it silently.
  - Every sub-goal states its deliverable as a concrete path or record, so \
  the workers after it can find it.
  """
  @default_candidates 3
  @max_candidates 8
  @max_ladder_temperature 0.9
  @default_eval_domain "quality-assessment"
  @default_eval_criteria """
  Score this proposed decomposition of a goal into a DAG of sub-goals. \
  Judge: (1) coverage — do the sub-goals genuinely cover the goal? \
  (2) dependency structure — are the depends_on edges correct and \
  minimal? (3) self-containment — is each sub-goal executable by a \
  worker seeing only its own text plus its dependencies' results? \
  (4) parsimony — is this the smallest DAG that covers the goal, with \
  no redundant or padding nodes?\
  """

  @doc false
  def draft_grammar do
    """
    root ::= "{" ws ["] "decision" ["] ws ":" ws decision ws "," ws ["] "rationale" ["] ws ":" ws string ws "," ws ["] "sub_goals" ["] ws ":" ws sub-goals ws "}"
    decision ::= ["] ("decompose" | "refuse") ["]
    sub-goals ::= "[" ws ( sub-goal ws ( "," ws sub-goal ws )* )? "]"
    sub-goal ::= "{" ws ( member ( "," ws member )* )? "}"
    member ::= string ws ":" ws value ws
    value ::= object | array | string | number | "true" | "false" | "null"
    object ::= "{" ws ( member ( "," ws member )* )? "}"
    array ::= "[" ws ( value ws ( "," ws value ws )* )? "]"
    string ::= ["] char* ["]
    char ::= [^"\\\\\\x7F\\x00-\\x1F] | "\\\\" (["\\\\bfnrt/] | "u" [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F] [0-9a-fA-F])
    number ::= "-"? ("0" | [1-9] [0-9]*) ("." [0-9]+)? ([eE] [-+]? [0-9]+)?
    ws ::= [ \\t\\n]{0,20}
    """
  end

  @spec decompose_goal(String.t(), map(), keyword()) ::
          {:ok, map()} | {:ok, :refused, map()} | {:error, term()}
  def decompose_goal(initiative_id, goal_spec, opts \\ [])
      when is_binary(initiative_id) and is_map(goal_spec) do
    goal = Map.get(goal_spec, "goal")

    if not is_binary(goal) or goal == "" do
      {:error, :invalid_goal_spec}
    else
      opts = with_capability_vocabulary(opts)

      emit_event(
        "plan_decompose_requested",
        Map.merge(
          %{
            "initiative_id" => initiative_id,
            "goal" => goal,
            "context" => Map.get(goal_spec, "context")
          },
          role_line_counts(opts)
        )
        |> Map.put("dag_affordances", @dag_affordances_version)
      )

      max = Keyword.get(opts, :max_sub_goals, default_max_sub_goals())

      case draft_validated(initiative_id, goal_spec, max, opts) do
        {:refused, info} ->
          emit_event(
            "plan_decompose_refused",
            Map.merge(string_keyed(info), %{
              "initiative_id" => initiative_id
            })
          )

          {:ok, :refused, info}

        {:drafted, sub_goals, rationale, attempts} ->
          draft = %{
            "initiative_id" => initiative_id,
            "goal" => goal,
            "rationale" => rationale,
            "sub_goals" => sub_goals,
            "constraints" => Keyword.get(opts, :constraints, %{}),
            "capability_vocabulary" => Keyword.get(opts, :capabilities, [])
          }

          emit_drafted(draft, %{"attempts" => attempts})

          if Keyword.get(opts, :propose?, true) do
            propose_to_gate(draft)
          else
            {:ok, %{status: :drafted, draft: draft}}
          end

        {:invalid, reason, attempts, sub_goal_count} ->
          emit_event("plan_decompose_refused", %{
            "initiative_id" => initiative_id,
            "reason" => "draft_validation_failed",
            "last_validation_error" => inspect(reason),
            "attempts" => attempts,
            "sub_goal_count" => sub_goal_count
          })

          {:error, :draft_validation_failed}
      end
    end
  end

  @spec decompose_goal_multi(String.t(), map(), keyword()) ::
          {:ok, map()} | {:ok, :refused, map()} | {:error, term()}
  def decompose_goal_multi(initiative_id, goal_spec, opts \\ [])
      when is_binary(initiative_id) and is_map(goal_spec) do
    goal = Map.get(goal_spec, "goal")
    n = Keyword.get(opts, :candidates, default_candidates())

    cond do
      not is_binary(goal) or goal == "" ->
        {:error, :invalid_goal_spec}

      not is_integer(n) or n < 1 or n > @max_candidates ->
        {:error, :invalid_candidate_count}

      true ->
        opts = with_capability_vocabulary(opts)

        emit_event(
          "plan_decompose_requested",
          Map.merge(
            %{
              "initiative_id" => initiative_id,
              "goal" => goal,
              "context" => Map.get(goal_spec, "context"),
              "candidates" => n
            },
            role_line_counts(opts)
          )
          |> Map.put("dag_affordances", @dag_affordances_version)
        )

        max = Keyword.get(opts, :max_sub_goals, default_max_sub_goals())

        candidates =
          1..n
          |> Enum.map(&draft_candidate(initiative_id, goal_spec, max, opts, &1, n))
          |> dedupe_candidates()

        for %{status: :drafted} = c <- candidates do
          emit_drafted(candidate_draft(c, initiative_id, goal, opts), %{"candidate" => c.index})
        end

        select_and_propose(initiative_id, goal, candidates, opts)
    end
  end

  @spec enact(String.t() | map(), keyword()) ::
          {:ok, Plan.t()} | {:ok, :observed, map()} | {:error, term()}
  def enact(ref_or_proposal, opts \\ [])

  def enact(ref, opts) when is_binary(ref) do
    case DecomposeGate.module().fetch(ref) do
      {:ok, %{status: :approved, draft: draft}} -> do_enact(draft, ref, opts)
      {:ok, %{status: :rejected}} -> {:error, :rejected}
      {:ok, %{status: :pending}} -> {:error, :pending}
      {:error, _} = err -> err
    end
  end

  def enact(%{status: :approved, draft: draft} = proposal, opts) when is_map(draft) do
    do_enact(draft, Map.get(proposal, :ref), opts)
  end

  def enact(%{} = _proposal, _opts), do: {:error, :not_approved}

  @spec parse_draft_response(String.t()) ::
          {:drafted, [map()], String.t()} | {:refused, map()}
  def parse_draft_response(response) when is_binary(response) do
    case Crane.RoutedCompletion.decode_object(response) do
      {:ok, %{"decision" => "decompose", "sub_goals" => sub_goals, "rationale" => rationale}}
      when is_list(sub_goals) ->
        {:drafted, sub_goals, rationale}

      {:ok, %{"decision" => "refuse", "rationale" => rationale}} ->
        {:refused, %{reason: :drafter_refused, rationale: rationale}}

      {:ok, _other} ->
        {:refused,
         %{
           reason: :unparseable_response,
           note: "drafter response was valid JSON but not in the documented shape"
         }}

      {:error, _} ->
        {:refused,
         %{
           reason: :unparseable_response,
           note: "drafter response held no JSON object",
           raw: String.slice(response, 0, 200)
         }}
    end
  end

  @spec validate_sub_goal_specs([map()], pos_integer()) :: :ok | {:error, atom()}
  def validate_sub_goal_specs(sub_goals, max_sub_goals) do
    ids = for sg <- sub_goals, is_map(sg), do: Map.get(sg, "id")
    id_set = MapSet.new(ids)

    cond do
      sub_goals == [] ->
        {:error, :empty_dag}

      length(sub_goals) > max_sub_goals ->
        {:error, :too_many_sub_goals}

      Enum.any?(sub_goals, &(not valid_spec_shape?(&1))) ->
        {:error, :invalid_sub_goal}

      Enum.any?(sub_goals, &(Map.has_key?(&1, "constraints") or Map.has_key?(&1, "metadata"))) ->
        {:error, :constraints_not_allowed}

      length(ids) != MapSet.size(id_set) ->
        {:error, :duplicate_id}

      Enum.any?(sub_goals, fn sg ->
        Enum.any?(Map.get(sg, "depends_on", []), &(not MapSet.member?(id_set, &1)))
      end) ->
        {:error, :unknown_dependency}

      cyclic?(sub_goals) ->
        {:error, :cyclic}

      true ->
        :ok
    end
  end

  @spec validation_feedback([map()], atom(), pos_integer()) :: String.t()
  def validation_feedback(sub_goals, reason, max_sub_goals)

  def validation_feedback(sub_goals, :unknown_dependency, _max) do
    defined = defined_id_set(sub_goals)

    dangling =
      for sg <- sub_goals,
          is_map(sg),
          deps = Map.get(sg, "depends_on", []),
          is_list(deps),
          dep <- deps,
          is_binary(dep),
          not MapSet.member?(defined, dep) do
        "  - sub-goal #{inspect(Map.get(sg, "id"))} lists #{inspect(dep)} in depends_on, " <>
          "but no sub-goal in the draft defines that id"
      end

    """
    The draft referenced dependency ids it never defined:

    #{Enum.join(dangling, "\n")}

    The ids that draft actually defined were: #{format_ids(defined)}.

    Every string in every "depends_on" list MUST exactly match the "id" of \
    another sub-goal in the SAME response. Either point the edge at one of \
    the ids above, add a sub-goal that defines the missing id, or drop the \
    edge.
    """
  end

  def validation_feedback(sub_goals, :duplicate_id, _max) do
    dupes =
      sub_goals
      |> Enum.filter(&is_map/1)
      |> Enum.map(&Map.get(&1, "id"))
      |> Enum.frequencies()
      |> Enum.filter(fn {_id, count} -> count > 1 end)
      |> Enum.map(&elem(&1, 0))

    """
    The draft used the same id for more than one sub-goal: #{format_ids(dupes)}.

    Every "id" must be unique across the whole DAG — duplicated ids make \
    the dependency edges ambiguous. Give each sub-goal its own distinct \
    kebab-case id.
    """
  end

  def validation_feedback(sub_goals, :cyclic, _max) do
    """
    The draft's dependency edges form a cycle, so no execution order \
    exists. The sub-goals that could not be ordered were: \
    #{format_ids(unordered_ids(sub_goals))}.

    depends_on expresses "must COMPLETE before this runs", so it must flow \
    in one direction only. Break the cycle: decide which of those sub-goals \
    genuinely runs first and remove the edge pointing back at it.
    """
  end

  def validation_feedback(sub_goals, :too_many_sub_goals, max) do
    """
    The draft contained #{length(sub_goals)} sub-goals, over the hard limit \
    of #{max}.

    Produce at most #{max} by merging steps that a single worker could do \
    together, or refuse if the goal genuinely cannot be covered within \
    #{max} sub-goals.
    """
  end

  def validation_feedback(_sub_goals, :constraints_not_allowed, _max) do
    """
    At least one sub-goal carried a "constraints" or "metadata" key. Those \
    are set by the orchestrator, never by you, and a draft containing them \
    is rejected outright.

    Emit only: "id", "goal", "depends_on", and optionally "capability" and \
    "priority".
    """
  end

  def validation_feedback(sub_goals, :invalid_sub_goal, _max) do
    offenders =
      sub_goals
      |> Enum.with_index(1)
      |> Enum.reject(fn {sg, _i} -> valid_spec_shape?(sg) end)
      |> Enum.map_join("\n", fn {sg, i} ->
        "  - sub-goal ##{i} (#{inspect(is_map(sg) && Map.get(sg, "id"))})"
      end)

    """
    At least one sub-goal was structurally malformed:

    #{offenders}

    Every sub-goal needs a non-empty string "id", a non-empty string \
    "goal", and "depends_on" as a list of strings (use [] when there are no \
    dependencies — never null, never a bare string).
    """
  end

  def validation_feedback(_sub_goals, :empty_dag, _max) do
    """
    The draft contained no sub-goals at all while still deciding to \
    decompose.

    Either produce at least one concrete sub-goal, or answer with decision \
    "refuse" and explain why the goal cannot be decomposed.
    """
  end

  def validation_feedback(_sub_goals, reason, _max) do
    "The draft failed validation with #{inspect(reason)}. Produce a " <>
      "corrected decomposition that satisfies every rule in the system prompt."
  end

  defp defined_id_set(sub_goals) do
    MapSet.new(for sg <- sub_goals, is_map(sg), do: Map.get(sg, "id"))
  end

  defp format_ids(ids) do
    case ids |> Enum.filter(&is_binary/1) |> Enum.sort() do
      [] -> "(none)"
      list -> Enum.map_join(list, ", ", &inspect/1)
    end
  end

  defp draft_validated(initiative_id, goal_spec, max, opts, attempt \\ 1, feedback \\ []) do
    case draft(initiative_id, goal_spec, max, opts, %{}, feedback) do
      {:refused, _info} = refusal ->
        refusal

      {:drafted, sub_goals, rationale} ->
        case validate_sub_goal_specs(sub_goals, max) do
          :ok ->
            {:drafted, sub_goals, rationale, attempt}

          {:error, reason} when attempt >= @max_draft_attempts ->
            {:invalid, reason, attempt, length(sub_goals)}

          {:error, reason} ->
            detail = validation_feedback(sub_goals, reason, max)

            emit_event("plan_decompose_draft_rejected", %{
              "initiative_id" => initiative_id,
              "reason" => inspect(reason),
              "attempt" => attempt,
              "max_attempts" => @max_draft_attempts,
              "sub_goal_count" => length(sub_goals),
              "injected_feedback" => detail
            })

            Logger.warning(
              "[decompose] draft attempt #{attempt}/#{@max_draft_attempts} for #{initiative_id} " <>
                "failed validation (#{inspect(reason)}) — redrafting with corrective context"
            )

            draft_validated(
              initiative_id,
              goal_spec,
              max,
              opts,
              attempt + 1,
              feedback ++ [%{attempt: attempt, reason: reason, detail: detail}]
            )
        end
    end
  end

  defp draft(initiative_id, goal_spec, max, opts, llm_overrides \\ %{}, feedback \\ []) do
    drafter = Keyword.get(opts, :drafter, &routed_drafter/2)

    messages = [
      %{role: "system", content: system_prompt()},
      %{role: "user", content: build_draft_prompt(initiative_id, goal_spec, max, opts, feedback)}
    ]

    llm_opts =
      @llm_opts
      |> Map.merge(llm_overrides)
      |> Map.put(:grammar, draft_grammar())

    case drafter.(messages, llm_opts) do
      {:ok, %{content: response}} ->
        parse_draft_response(response)

      {:ok, response} when is_binary(response) ->
        parse_draft_response(response)

      {:error, reason} ->
        Logger.warning("[decompose] LLM drafting failed: #{inspect(reason)}")

        {:refused,
         %{
           reason: :llm_unavailable,
           note: "LLM call failed (#{inspect(reason)}); decomposition deferred"
         }}
    end
  end

  defp routed_drafter(messages, llm_opts) do
    Crane.ToolCompletion.chat(nil, messages, llm_opts, purpose: :decompose_draft)
  end

  defp system_prompt do
    """
    You are a work-decomposition assistant for an orchestration engine. \
    Given a goal, decompose it into a DAG of concrete sub-goals with \
    dependency edges. Each sub-goal must be independently executable by a \
    worker that sees only that sub-goal's text (plus the results of its \
    dependencies), so make every sub-goal self-contained and specific.

    IMPORTANT: Refusal is a normal, expected outcome. If the goal is too \
    vague, too small to need decomposition, contradictory, or outside what \
    a plan of concrete work items can express, you MUST refuse rather than \
    force a decomposition.

    Rules:
    - ids: short, unique, kebab-case (e.g. "sg-gather-data").
    - depends_on: list of ids of sub-goals that must COMPLETE first. \
    Sub-goals with no dependencies run concurrently. Never reference an id \
    you did not define. Never create dependency cycles.
    - Do NOT include a "constraints" or "metadata" key anywhere.
    - Prefer the smallest DAG that genuinely covers the goal.

    Output format (JSON only, no markdown fences):
    - Decomposing: {"decision": "decompose", "rationale": "why this shape", \
    "sub_goals": [{"id": "...", "goal": "...", "depends_on": [...], \
    "capability": "optional-routing-hint", "priority": 5}]}
    - Refusing: {"decision": "refuse", "rationale": "why", "sub_goals": []}
    """
  end

  defp with_capability_vocabulary(opts) do
    if Keyword.has_key?(opts, :capabilities) do
      opts
    else
      {vocabulary, role_lines} =
        try do
          {Crane.ExpertiseDirectoryServer.routable_agent_capabilities(),
           Crane.ExpertiseDirectoryServer.acting_role_lines()}
        rescue
          e ->
            Crane.FailSoft.record("decompose.with_capability_vocabulary", e)
            {[], nil}
        catch
          :exit, reason ->
            Crane.FailSoft.record("decompose.with_capability_vocabulary", {:exit, reason})
            {[], nil}
        end

      opts
      |> Keyword.put(:capabilities, vocabulary)
      |> Keyword.put(:role_lines, role_lines)
    end
  end

  defp role_line_counts(opts) do
    case Keyword.fetch(opts, :role_lines) do
      :error ->
        %{}

      {:ok, nil} ->
        %{"role_lines_missing" => nil}

      {:ok, %{lines: lines, missing: missing}} ->
        %{
          "role_lines_missing" => length(missing),
          "role_lines_rendered" => length(lines),
          "role_lines_missing_ids" => missing
        }
    end
  end

  defp role_block(%{lines: [_ | _] = lines}) do
    rows = Enum.map(lines, fn {id, line} -> "- #{id}: #{line}" end)
    [""] ++ [@role_block_heading] ++ rows ++ ["", @name_the_gap]
  end

  defp role_block(_), do: []

  defp build_draft_prompt(initiative_id, goal_spec, max, opts, feedback \\ []) do
    capabilities = Keyword.get(opts, :capabilities, [])

    cap_block =
      if capabilities == [] do
        ""
      else
        "\n## Available capability routing hints (optional per sub-goal)\n\n" <>
          "A listed capability runs that sub-goal as the specialist that declares it. Omit " <>
          "\"capability\" when any capable agent can do the work. Name one NOT on this list only " <>
          "when the sub-goal needs a specialist none of these provide: that is recorded as a " <>
          "missing specialist.\n\n" <>
          Enum.join(capabilities ++ role_block(Keyword.get(opts, :role_lines)), "\n")
      end

    context_block =
      case Map.get(goal_spec, "context") do
        c when is_binary(c) and c != "" -> "\n## Context\n\n#{c}\n"
        _ -> ""
      end

    """
    ## Goal to decompose (initiative: #{initiative_id})

    #{Map.get(goal_spec, "goal")}
    #{context_block}#{cap_block}
    #{@how_the_plan_runs}
    ## Limits

    At most #{max} sub-goals. If the goal needs more, refuse and say so in \
    the rationale.
    #{correction_block(feedback)}
    """
  end

  defp correction_block([]), do: ""

  defp correction_block(feedback) do
    attempts =
      Enum.map_join(feedback, "\n\n", fn %{attempt: n, reason: reason, detail: detail} ->
        "### Rejected attempt #{n} — #{reason}\n\n#{String.trim(detail)}"
      end)

    """

    ## YOUR PREVIOUS #{length(feedback)} ATTEMPT(S) WERE REJECTED — DO NOT REPEAT THEM

    Each draft below failed structural validation and was discarded. Read \
    every one, then produce a NEW decomposition that does not make any of \
    these mistakes. Do not simply re-emit a previous draft.

    #{attempts}

    If you cannot produce a DAG that satisfies all of the above, refuse \
    (decision "refuse") and explain why in the rationale — a refusal is a \
    better answer than another invalid graph.
    """
  end

  defp draft_candidate(initiative_id, goal_spec, max, opts, index, n) do
    temperature = ladder_temperature(index, n)
    base = %{index: index, temperature: temperature}

    case draft(initiative_id, goal_spec, max, opts, %{temperature: temperature}) do
      {:refused, info} ->
        Map.merge(base, %{status: :refused, reason: info[:reason]})

      {:drafted, sub_goals, rationale} ->
        case validate_sub_goal_specs(sub_goals, max) do
          :ok ->
            Map.merge(base, %{status: :drafted, sub_goals: sub_goals, rationale: rationale})

          {:error, reason} ->
            Map.merge(base, %{status: :invalid, reason: reason})
        end
    end
  end

  defp ladder_temperature(_index, 1), do: @llm_opts.temperature

  defp ladder_temperature(index, n) do
    base = @llm_opts.temperature
    step = (@max_ladder_temperature - base) / (n - 1)
    Float.round(base + step * (index - 1), 3)
  end

  defp dedupe_candidates(candidates) do
    {out, _seen} =
      Enum.map_reduce(candidates, MapSet.new(), fn
        %{status: :drafted, sub_goals: sgs} = c, seen ->
          if MapSet.member?(seen, sgs) do
            {%{c | status: :duplicate}, seen}
          else
            {c, MapSet.put(seen, sgs)}
          end

        c, seen ->
          {c, seen}
      end)

    out
  end

  defp select_and_propose(initiative_id, goal, candidates, opts) do
    case Enum.filter(candidates, &(&1.status == :drafted)) do
      [] ->
        ranking = Enum.map(candidates, &ranking_entry/1)

        emit_event("plan_decompose_refused", %{
          "initiative_id" => initiative_id,
          "reason" => "no_viable_candidates",
          "candidates" => ranking
        })

        {:ok, :refused, %{reason: :no_viable_candidates, candidates: ranking}}

      [only] ->
        finish(initiative_id, goal, candidates, only, "skipped_single_candidate", opts)

      _two_or_more ->
        domain = Keyword.get(opts, :eval_domain, @default_eval_domain)
        criteria = Keyword.get(opts, :eval_criteria, @default_eval_criteria)
        evaluator = Keyword.get(opts, :evaluator, &default_evaluator/3)

        evaluated =
          Enum.map(candidates, fn
            %{status: :drafted} = c -> evaluate_candidate(evaluator, goal, c, domain, criteria)
            c -> c
          end)

        scored = Enum.filter(evaluated, &(&1.status == :drafted and is_number(&1[:score])))

        if scored == [] do
          winner =
            evaluated
            |> Enum.filter(&(&1.status == :drafted))
            |> Enum.min_by(& &1.index)

          finish(initiative_id, goal, evaluated, winner, "unavailable", opts)
        else
          winner = Enum.min_by(scored, fn c -> {-c.score, c.index} end)
          finish(initiative_id, goal, evaluated, winner, "ranked", opts)
        end
    end
  end

  defp finish(initiative_id, goal, candidates, winner, eval_status, opts) do
    ranking = Enum.map(candidates, &ranking_entry/1)

    selection = %{
      "mode" => "multi",
      "candidates" => length(candidates),
      "eval_domain" => Keyword.get(opts, :eval_domain, @default_eval_domain),
      "eval_status" => eval_status,
      "winner" => winner.index,
      "ranking" => ranking
    }

    emit_event("plan_decompose_ranked", Map.put(selection, "initiative_id", initiative_id))

    draft =
      winner
      |> candidate_draft(initiative_id, goal, opts)
      |> Map.put("selection", selection)

    case propose_to_gate(draft) do
      {:ok, result} -> {:ok, Map.put(result, :selection, selection)}
      other -> other
    end
  end

  defp candidate_draft(c, initiative_id, goal, opts) do
    %{
      "initiative_id" => initiative_id,
      "goal" => goal,
      "rationale" => c.rationale,
      "sub_goals" => c.sub_goals,
      "constraints" => Keyword.get(opts, :constraints, %{}),
      "capability_vocabulary" => Keyword.get(opts, :capabilities, [])
    }
  end

  defp evaluate_candidate(evaluator, goal, c, domain, criteria) do
    artifact =
      Jason.encode!(%{"goal" => goal, "rationale" => c.rationale, "sub_goals" => c.sub_goals})

    case evaluator.(artifact, domain, criteria) do
      {:ok, %{score: score} = ev} when is_number(score) ->
        Map.merge(c, %{score: score, assessment: Map.get(ev, :assessment)})

      {:error, kind, msg} ->
        Logger.warning("[decompose] candidate #{c.index} evaluation failed: #{kind}: #{msg}")
        Map.put(c, :eval_error, to_string(kind))

      other ->
        Logger.warning(
          "[decompose] candidate #{c.index} evaluator returned unexpected shape: #{inspect(other)}"
        )

        Map.put(c, :eval_error, "unexpected_return")
    end
  end

  defp default_evaluator(artifact, domain, criteria) do
    Crane.Tools.Evaluate.execute(%{
      "__job_id__" => nil,
      "artifact" => artifact,
      "domain" => domain,
      "criteria" => criteria
    })
  end

  defp ranking_entry(c) do
    %{
      "candidate" => c.index,
      "temperature" => c.temperature,
      "status" => Atom.to_string(c.status),
      "sub_goal_count" => if(c[:sub_goals], do: length(c.sub_goals)),
      "reason" => c[:reason] && to_string(c[:reason]),
      "score" => c[:score],
      "assessment" => c[:assessment],
      "eval_error" => c[:eval_error]
    }
  end

  defp default_candidates do
    Application.get_env(:crane, :decompose_candidates, @default_candidates)
  end

  defp emit_drafted(draft, extra \\ %{}) do
    emit_event(
      "plan_decompose_drafted",
      Map.merge(
        %{
          "initiative_id" => draft["initiative_id"],
          "rationale" => draft["rationale"],
          "sub_goal_count" => length(draft["sub_goals"]),
          "sub_goals" => draft["sub_goals"]
        },
        extra
      )
    )
  end

  defp propose_to_gate(draft) do
    gate = DecomposeGate.module()

    case gate.propose(draft) do
      {:ok, %{status: status} = gate_result} ->
        emit_event("plan_decompose_proposed", %{
          "initiative_id" => draft["initiative_id"],
          "gate" => inspect(gate),
          "ref" => Map.get(gate_result, :ref),
          "routed_to" => Map.get(gate_result, :routed_to),
          "status" => Atom.to_string(status)
        })

        {:ok,
         %{
           status: if(status == :approved, do: :approved, else: :proposed),
           ref: Map.get(gate_result, :ref),
           routed_to: Map.get(gate_result, :routed_to),
           draft: draft
         }}

      {:error, reason} ->
        {:error, {:gate, reason}}
    end
  end

  defp do_enact(draft, ref, opts) do
    initiative_id = draft["initiative_id"]
    specs = build_submit_specs(draft, ref)

    case Application.get_env(:crane, :decompose_mode, :observe) do
      :observe ->
        emit_event("plan_decompose_observed", %{
          "initiative_id" => initiative_id,
          "ref" => ref,
          "verdict" => "would_submit",
          "sub_goal_count" => length(specs),
          "sub_goal_specs" => specs
        })

        {:ok, :observed,
         %{
           "verdict" => :would_submit,
           "initiative_id" => initiative_id,
           "sub_goal_count" => length(specs)
         }}

      :enact ->
        case Engine.submit_plan(initiative_id, specs, Keyword.take(opts, [:metadata])) do
          {:ok, plan} ->
            DecomposeGate.module().mark_enacted(ref)

            emit_event("plan_decompose_enacted", %{
              "initiative_id" => initiative_id,
              "ref" => ref,
              "plan_id" => plan.id,
              "sub_goal_count" => length(specs)
            })

            {:ok, plan}

          {:error, _} = err ->
            err
        end
    end
  end

  defp build_submit_specs(draft, ref) do
    constraints = translate_constraints(draft["constraints"] || %{})
    vocabulary_offered = match?([_ | _], draft["capability_vocabulary"])

    Enum.map(draft["sub_goals"], fn sg ->
      base = %{
        "id" => sg["id"],
        "goal" => sg["goal"],
        "depends_on" => sg["depends_on"] || [],
        "capability" => sg["capability"],
        "priority" => sg["priority"] || 5,
        "metadata" => %{
          decomposed_by: "decompose_goal",
          gate_ref: ref,
          rationale: draft["rationale"],
          capability_vocabulary_offered: vocabulary_offered
        }
      }

      if map_size(constraints) > 0 do
        Map.put(base, "constraints", constraints)
      else
        base
      end
    end)
  end

  defp translate_constraints(constraints) when is_map(constraints) do
    known = %{"deny_tools" => :deny_tools, "max_tool_calls" => :max_tool_calls}

    Enum.reduce(constraints, %{}, fn
      {k, v}, acc when is_map_key(known, k) ->
        Map.put(acc, known[k], v)

      {k, v}, acc when is_atom(k) and k in [:deny_tools, :max_tool_calls] ->
        Map.put(acc, k, v)

      {k, _v}, acc ->
        Logger.warning("[decompose] dropping unrecognized constraint key #{inspect(k)}")
        acc
    end)
  end

  defp valid_spec_shape?(sg) when is_map(sg) do
    id = Map.get(sg, "id")
    goal = Map.get(sg, "goal")
    deps = Map.get(sg, "depends_on", [])

    is_binary(id) and id != "" and
      is_binary(goal) and goal != "" and
      is_list(deps) and Enum.all?(deps, &is_binary/1)
  end

  defp valid_spec_shape?(_), do: false
  defp cyclic?(sub_goals), do: unordered_ids(sub_goals) != []

  defp unordered_ids(sub_goals) do
    plan =
      Enum.reduce(sub_goals, Plan.new("dryrun", "dryrun"), fn sg, acc ->
        built = SubGoal.new(sg["id"], sg["goal"], depends_on: Map.get(sg, "depends_on", []))

        case Plan.add_sub_goal(acc, built) do
          {:ok, updated} -> updated
          {:error, _} -> acc
        end
      end)

    plan.sub_goals
    |> Map.keys()
    |> Enum.reject(&(&1 in plan.execution_order))
  end

  defp default_max_sub_goals do
    Application.get_env(:crane, :decompose_max_sub_goals, @default_max_sub_goals)
  end

  defp string_keyed(map) do
    Map.new(map, fn {k, v} -> {to_string(k), v} end)
  end

  defp emit_event(type, payload) do
    Crane.EventLog.append(@stream, type, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end
end
