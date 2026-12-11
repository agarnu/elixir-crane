# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Compaction do
  @moduledoc """
  Builds the compaction checkpoint that stands in for a job's evicted turns when the working
  context is trimmed. It summarizes those turns into decisions, tools used, errors, and open
  loops, adds a retrieval reference to the archived chunk, and merges in collaborator and
  pinned-constraint data from the actor's soul. It also records a compaction event on the
  job's event log and renders the checkpoint as text for the next context window.
  - extract/3: summarizes evicted turns into decisions, tools, errors, and open loops.
  - build_checkpoint/3: assembles a Checkpoint struct and appends a compaction_checkpoint
    event to the job log.
  - system_pinned_constraints/0: fixed constraints that are merged into every checkpoint.
  - format_checkpoint/1: renders a checkpoint as prompt text with capped item lists.
  """

  alias Crane.{EventLog, ExpertiseDirectoryServer}
  require Logger

  defmodule Checkpoint do
    @moduledoc false
    defstruct [
      :actor_id,
      :job_id,
      :current_goal,
      :step,
      :max_steps,
      :active_collaborators,
      :decisions,
      :open_loops,
      :tools_used,
      :errors_seen,
      :retrieval_hooks,
      :pinned_constraints,
      :compacted_at
    ]
  end

  @spec extract(String.t(), list(map()), keyword()) :: map()
  def extract(job_id, evicted_turns, opts \\ []) do
    chunk_id = Keyword.get(opts, :chunk_id, "#{job_id}:evicted")

    decisions =
      evicted_turns
      |> Enum.chunk_every(2)
      |> Enum.filter(fn
        [%{role: "tool_call"}, %{role: "observation"}] -> true
        _ -> false
      end)
      |> Enum.map(fn [call, obs] ->
        tool = call.meta[:tool_name] || "?"
        ok = match?(%{ok: true}, obs.content)
        outcome = if ok, do: "success", else: "fail:#{obs.meta[:failure_class]}"
        %{tool: tool, outcome: outcome}
      end)

    tools_used =
      evicted_turns
      |> Enum.map(& &1.meta[:tool_name])
      |> Enum.reject(&is_nil/1)
      |> Enum.reject(&(&1 == "__llm__"))
      |> Enum.uniq()

    errors_seen =
      evicted_turns
      |> Enum.filter(fn t -> t.role == "observation" and t.meta[:failure_class] != nil end)
      |> Enum.map(fn t -> %{failure_class: t.meta[:failure_class], tool: t.meta[:tool_name]} end)
      |> Enum.uniq()

    open_loops =
      evicted_turns
      |> Enum.filter(fn t ->
        t.role == "observation" and
          (match?(%{ok: false}, t.content) or match?(%{recovered: true}, t.content))
      end)
      |> Enum.map(fn t ->
        fc = t.meta[:failure_class]
        tool = t.meta[:tool_name]
        "#{tool} #{if fc, do: "failed (#{fc})", else: "partial"}"
      end)

    %{
      decisions: decisions,
      open_loops: open_loops,
      tools_used: tools_used,
      errors_seen: errors_seen,
      turn_count: length(evicted_turns),
      retrieval_hooks: %{
        chunk_id: chunk_id,
        tools: tools_used,
        failure_classes: Enum.map(errors_seen, & &1.failure_class) |> Enum.uniq()
      }
    }
  end

  @spec build_checkpoint(String.t(), map(), map()) :: %Checkpoint{}
  def build_checkpoint(job_id, payload, extraction) do
    actor_id = Map.get(payload, :actor_id) || Map.get(payload, "actor_id")
    goal = Map.get(payload, :goal) || Map.get(payload, "goal", "?")
    step = Map.get(payload, :step, "?")
    max_steps = Map.get(payload, :max_steps, "?")

    collaborators =
      if actor_id do
        soul = ExpertiseDirectoryServer.get_soul(actor_id)
        if soul, do: Map.get(soul, :neighborhood, []), else: []
      else
        []
      end

    pinned =
      if actor_id do
        soul = ExpertiseDirectoryServer.get_soul(actor_id)
        if soul, do: Map.get(soul, :pinned_constraints, []), else: []
      else
        []
      end

    pinned = Enum.uniq(pinned ++ system_pinned_constraints())

    checkpoint = %Checkpoint{
      actor_id: actor_id,
      job_id: job_id,
      current_goal: goal,
      step: step,
      max_steps: max_steps,
      active_collaborators: collaborators,
      decisions: extraction.decisions,
      open_loops: extraction.open_loops,
      tools_used: extraction.tools_used,
      errors_seen: extraction.errors_seen,
      retrieval_hooks: extraction.retrieval_hooks,
      pinned_constraints: pinned,
      compacted_at: DateTime.to_iso8601(DateTime.utc_now())
    }

    EventLog.append("job:#{job_id}", "compaction_checkpoint", %{
      actor_id: actor_id,
      step: step,
      decisions_count: length(extraction.decisions),
      open_loops: extraction.open_loops,
      tools_used: extraction.tools_used,
      chunk_id: extraction.retrieval_hooks.chunk_id
    })

    checkpoint
  end

  @spec system_pinned_constraints() :: [String.t()]
  def system_pinned_constraints do
    [
      "Mount policy: containers bind-mount only the data paths the install declares",
      "Egress firewall: never extend the allowlist without the operator's explicit instruction",
      "Audit trail: internet-exposed containers require append-only audit log",
      "Skill imports: never install autonomously; flag to the operator; quarantine and scan"
    ]
  end

  @spec format_checkpoint(%Checkpoint{}) :: String.t()
  def format_checkpoint(%Checkpoint{} = cp) do
    turn_count = length(cp.decisions)

    parts = [
      "[Compaction checkpoint — #{turn_count} actions archived]",
      "Goal: #{cp.current_goal}",
      "Progress: step #{cp.step}/#{cp.max_steps} (job #{cp.job_id})"
    ]

    parts =
      if cp.decisions != [] do
        decision_lines =
          cp.decisions
          |> Enum.take(5)
          |> Enum.map(fn d -> "#{d.tool}→#{d.outcome}" end)
          |> Enum.join(", ")

        parts ++ ["Prior actions: #{decision_lines}"]
      else
        parts
      end

    parts =
      if cp.tools_used != [] do
        parts ++ ["Tools used: #{Enum.join(cp.tools_used, ", ")}"]
      else
        parts
      end

    parts =
      if cp.open_loops != [] do
        parts ++ ["Open issues: #{Enum.join(Enum.take(cp.open_loops, 3), "; ")}"]
      else
        parts
      end

    parts =
      if cp.errors_seen != [] do
        err_summary =
          cp.errors_seen
          |> Enum.take(3)
          |> Enum.map(fn e -> "#{e.tool}:#{e.failure_class}" end)
          |> Enum.join(", ")

        parts ++ ["Errors: #{err_summary}"]
      else
        parts
      end

    parts =
      if cp.active_collaborators != [] do
        parts ++ ["Collaborators: #{Enum.join(cp.active_collaborators, ", ")}"]
      else
        parts
      end

    hooks = cp.retrieval_hooks
    parts = parts ++ ["Retrieve details: chunk #{hooks.chunk_id}"]
    pinned = cp.pinned_constraints || []

    parts =
      if pinned != [] do
        parts ++
          [
            "[PINNED CONSTRAINTS — never override, never omit]"
            | Enum.map(pinned, &("• " <> &1))
          ]
      else
        parts
      end

    Enum.join(parts, "\n")
  end

  @spec format_extraction(String.t(), map(), map()) :: String.t()
  def format_extraction(job_id, extraction, payload) do
    cp = build_checkpoint(job_id, payload, extraction)
    format_checkpoint(cp)
  end
end
