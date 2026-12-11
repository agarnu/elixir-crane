# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhaseLive do
  @moduledoc """
  Tracks the phase of a scope, a set of jobs sharing a correlation id. Each observed step
  yields a phase reading from a self-report, the tool sequence, or artifact evidence, which is
  recorded as a mark and can advance the scope's epoch. The module also builds the phase
  status text for an actor's next prompt and routes phase reopen proposals through pipeline
  governance. Observation errors are logged and never fail the job.

  - observe_step/4 records a step's reading and hold requests, returning :disabled when off.
  - prompt_line/3 renders the phase status text for an actor.
  - request_reopen/5 proposes a phase reopen as a pipeline decision.
  - apply_reopen/4 enacts a passed reopen decision.
  - The :phase_live_enabled config key (default false) gates all of it.
  """

  require Logger

  alias Crane.{ContextBuffer, ContextHistory, EventLog, PhaseFork, PhaseInference, PhaseState}
  alias Crane.Governance.{ForkTrigger, Pipeline, PipelineServer}

  @server Crane.PhaseState
  @max_artifact_chars 400

  def enabled?, do: Application.get_env(:crane, :phase_live_enabled, false)

  def scope_of(job_id, payload) when is_map(payload) do
    payload[:correlation_id] || payload["correlation_id"] || job_id
  end

  def observe_step(job_id, parsed, payload, opts \\ []) do
    if enabled?() do
      server = Keyword.get(opts, :server, @server)
      scope = scope_of(job_id, payload)
      actor = payload[:actor_id] || payload["actor_id"] || job_id
      turns = ContextBuffer.get(job_id)
      hold = parsed[:hold]

      if hold == true or is_binary(hold) do
        reason = if is_binary(hold), do: hold
        {:ok, result} = PhaseState.hold(server, scope, actor, reason)

        Logger.info(
          "[phase_live] #{actor} HOLDs in scope #{scope} " <>
            "(honored: #{result.honored}, gate: #{result.gate}, " <>
            "budget #{result.holds_used}/#{result.hold_budget}, s_adv now #{result.s_adv})"
        )
      end

      case reduce_reading(parsed, turns) do
        nil ->
          :no_reading

        {phase, kind} ->
          evidence = build_evidence(job_id, parsed, turns)

          case PhaseState.mark(server, scope, actor, phase, kind, evidence) do
            {:ok, {:epoch_advanced, new_epoch, new_phase}} ->
              Logger.info(
                "[phase_live] scope #{scope} advanced to epoch #{new_epoch} (#{new_phase}) " <>
                  "on #{actor}'s #{kind} mark (#{phase})"
              )

              fork_opts = Keyword.take(opts, [:fork_opts])
              check = consistency_check(scope, actor, new_epoch, new_phase, turns, parsed, job_id)

              forks = ForkTrigger.handle_advance(server, scope, new_epoch, fork_opts)
              forks = prearm_fork(check, forks, Keyword.get(opts, :fork_opts, []))
              Crane.PhaseRejoin.note_advance(scope, new_epoch)
              maybe_roll_cycle(server, scope, new_phase, opts)

              {:ok, {:epoch_advanced, new_epoch, new_phase, forks}}

            {:ok, :marked} ->
              {:ok, :marked}
          end
      end
    else
      :disabled
    end
  rescue
    e ->
      Logger.debug("[phase_live] observe_step failed (non-fatal): #{Exception.message(e)}")
      :error
  catch
    kind, reason ->
      Logger.debug("[phase_live] observe_step failed (non-fatal): #{inspect({kind, reason})}")
      :error
  end

  def prompt_line(job_id, payload, opts \\ []) do
    if enabled?() do
      server = Keyword.get(opts, :server, @server)
      scope = scope_of(job_id, payload)
      actor = payload[:actor_id] || payload["actor_id"] || job_id
      actors = PhaseState.phases(server, scope)

      if map_size(actors) > 0 do
        {epoch, phase} = PhaseState.position(server, scope)
        pressure = PhaseState.pressure(server, scope)
        settled_idx = PhaseInference.phase_index(phase)

        base =
          "SCOPE PHASE — epoch #{epoch}, settled phase `#{phase}`.\n" <>
            completion_line(PhaseState.completion(server, scope)) <>
            you_line(actors[actor], settled_idx) <>
            neighbourhood_line(actors, actor, settled_idx)

        if pressure.imminent and pressure.target do
          base <>
            pending_transition_copy(
              phase,
              pressure.target,
              PhaseState.hold_status(server, scope, actor)
            )
        else
          base <>
            "Holding out is legitimate while you have concrete unfinished work; " <>
            "if you do not, join the settled phase."
        end
      end
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp pending_transition_copy(phase, target, %{used: used, budget: budget, remaining: remaining}) do
    head =
      "PENDING TRANSITION: this scope is moving to `#{target}` at the end of " <>
        "this turn. This is decided from the work itself, not from anyone's report, and " <>
        "needs no confirmation from you.\n"

    cond do
      remaining <= 0 ->
        head <>
          "HOLD BUDGET EXHAUSTED (#{used}/#{budget} used this cycle): the transition " <>
          "proceeds. Do not set \"hold\" — unfinished work is handed off to a follow-up " <>
          "fork, not blocked on."

      remaining == 1 ->
        head <>
          "TO OBJECT — LAST HOLD (#{used}/#{budget} used this cycle): set " <>
          "\"hold\": \"<reason>\" naming the exact unfinished `#{phase}` step the move " <>
          "would cut off. After this one the transition proceeds regardless, so wrap the " <>
          "work up; anything unfinished is handed off to a follow-up fork."

      true ->
        used_note = if used > 0, do: " (#{used}/#{budget} holds used this cycle)", else: ""

        head <>
          "TO OBJECT#{used_note}: if the move would cut off a concrete unfinished " <>
          "`#{phase}` step, set \"hold\": \"<reason>\" naming that exact step — the file, " <>
          "question, or check you will complete next. If you cannot name one, do " <>
          "nothing — the change is automatic at the end of this turn."
    end
  end

  defp completion_line(nil), do: ""

  defp completion_line(%{} = c) do
    by =
      case c do
        %{type: :leader, leader: leader, group: group} ->
          "group leader #{leader} (group #{group})"

        %{type: :vote, pipeline: id} ->
          "a passed completion vote (pipeline #{id})"

        _ ->
          "a governance action"
      end

    "REGISTERED COMPLETE: this scope's work was registered complete by #{by}. " <>
      "If you have concrete unfinished work you are allowed to continue it — " <>
      "the registration stops nothing — but open no new lines of work, and wind " <>
      "down once your current thread is finished.\n"
  end

  defp you_line(nil, _settled_idx), do: "YOU: no mark in this scope yet.\n"

  defp you_line(mark, settled_idx) do
    idx = PhaseInference.phase_index(mark.phase)
    mismatch = Map.get(mark, :mismatch_turns, 0)

    relation =
      cond do
        idx == settled_idx -> "aligned"
        idx > settled_idx -> "#{idx - settled_idx} phase(s) ahead"
        mismatch > 1 -> "#{settled_idx - idx} phase(s) behind, #{mismatch} turns running"
        true -> "#{settled_idx - idx} phase(s) behind"
      end

    "YOU: `#{mark.phase}` (#{kind_words(mark.kind)}), #{relation}.\n"
  end

  defp neighbourhood_line(actors, actor, settled_idx) do
    others = map_size(actors)

    behind =
      Enum.count(actors, fn {_a, m} -> PhaseInference.phase_index(m.phase) < settled_idx end)

    you_behind? =
      case actors[actor] do
        %{phase: p} -> PhaseInference.phase_index(p) < settled_idx
        _ -> false
      end

    suffix = if you_behind? and behind == 1, do: " (you)", else: ""

    "NEIGHBOURHOOD: #{others} actor(s) marked — #{others - behind} at or ahead of settled, " <>
      "#{behind} behind#{suffix}.\n"
  end

  defp kind_words(:artifact), do: "from artifact evidence"
  defp kind_words(:inferred), do: "inferred from tool sequence"
  defp kind_words(:self_report), do: "self-reported"
  defp kind_words(other), do: to_string(other)

  def request_reopen(scope, phase, requested_by, evidence \\ nil, opts \\ []) do
    PipelineServer.propose(
      Keyword.get(opts, :pipelines, PipelineServer),
      :phase_reopen,
      %{"scope" => to_string(scope), "phase" => to_string(phase), "evidence" => evidence},
      requested_by,
      threshold:
        {:quorum, %{rule: :supermajority, required: Keyword.get(opts, :quorum_required, 3)}}
    )
  end

  def apply_reopen(scope, phase, pipeline_id, opts \\ []) do
    server = Keyword.get(opts, :server, @server)
    pipelines = Keyword.get(opts, :pipelines, PipelineServer)

    case PipelineServer.get(pipelines, pipeline_id) do
      nil ->
        {:error, :decision_not_found}

      %Pipeline{kind: :phase_reopen, enacted_at: at} when not is_nil(at) ->
        {:error, :already_enacted}

      %Pipeline{kind: :phase_reopen, status: :passed} ->
        with {:ok, position} <- PhaseState.apply_reopen(server, scope, phase, pipeline_id) do
          PipelineServer.enact(pipelines, pipeline_id)
          {:ok, position}
        end

      %Pipeline{kind: :phase_reopen} ->
        {:error, :decision_not_approved}

      _ ->
        {:error, :wrong_decision_type}
    end
  end

  @doc false
  def reduce_reading(parsed, turns) do
    self_report =
      validate_phase(parsed[:phase]) ||
        case PhaseInference.parse_self_report(parsed[:thought] || "") do
          {:ok, phase} -> phase
          :none -> nil
        end

    artifact =
      if Enum.any?(turns, &((&1[:role] || &1["role"]) == "observation")),
        do: PhaseInference.artifact_phase(turns),
        else: nil

    inferred =
      case PhaseInference.infer_current(tool_sequence(turns) ++ List.wrap(parsed[:tool])) do
        :unknown -> nil
        phase -> phase
      end

    cond do
      artifact -> {artifact, :artifact}
      inferred -> {inferred, :inferred}
      self_report -> {self_report, :self_report}
      true -> nil
    end
  end

  defp validate_phase(phase) when is_atom(phase) and not is_nil(phase) do
    if phase in PhaseInference.phases(), do: phase, else: nil
  end

  defp validate_phase(_), do: nil

  defp tool_sequence(turns) do
    for t <- turns,
        (t[:role] || t["role"]) == "tool_call",
        meta = t[:meta] || t["meta"] || %{},
        tn = meta[:tool_name] || meta["tool_name"],
        not is_nil(tn),
        do: tn
  end

  defp consistency_check(scope, actor, new_epoch, new_phase, turns, parsed, job_id) do
    if Enum.any?(turns, &((&1[:role] || &1["role"]) == "observation")) do
      observed = PhaseInference.artifact_phase(Enum.take(turns, -3))
      proposed_idx = PhaseInference.phase_index(new_phase)
      observed_idx = PhaseInference.phase_index(observed)
      consistent = observed_idx >= proposed_idx - 1

      EventLog.append("phase:#{scope}", "consistency_check", %{
        actor: actor,
        observed: observed,
        proposed: new_phase,
        consistent: consistent,
        new_epoch: new_epoch
      })

      %{
        consistent: consistent,
        actor: actor,
        scope: scope,
        observed: observed,
        epoch: new_epoch - 1,
        evidence: build_evidence(job_id, parsed, turns)
      }
    end
  rescue
    _ -> nil
  end

  defp prearm_fork(%{consistent: false} = check, forks, fork_opts) do
    already_forked =
      MapSet.new(forks.dissent_forks ++ forks.timeout_forks ++ forks.handoff_forks, & &1.actor)

    if check.actor in already_forked do
      forks
    else
      wip = %{
        actor: check.actor,
        scope: check.scope,
        epoch: check.epoch,
        phase: check.observed,
        artifact: check.evidence[:artifact],
        context_ref: check.evidence[:context_ref]
      }

      outcome = PhaseFork.fork_from(:merge_window_missed, wip, fork_opts)

      %{
        forks
        | timeout_forks:
            forks.timeout_forks ++ [%{actor: check.actor, outcome: outcome, prearmed: true}]
      }
    end
  end

  defp prearm_fork(_check, forks, _fork_opts), do: forks

  defp maybe_roll_cycle(server, scope, :decision, opts) do
    case PhaseState.roll_cycle(server, scope) do
      {:ok, {rolled_epoch, :exploration}} ->
        Logger.info(
          "[phase_live] scope #{scope} cycle complete — rolled to epoch #{rolled_epoch} (exploration)"
        )

        Crane.PhaseRejoin.note_rollover(scope, rolled_epoch)

        Crane.Governance.WorkCompletion.maybe_propose_on_rollover(
          scope,
          Keyword.merge([phase_state: server], Keyword.take(opts, [:pipelines]))
        )

        {rolled_epoch, :exploration}

      _ ->
        nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp maybe_roll_cycle(_server, _scope, _phase, _opts), do: nil

  defp build_evidence(job_id, parsed, turns) do
    ref =
      case ContextHistory.read_all_chunks(job_id) |> List.last() do
        %{"chunk_id" => chunk_id} = chunk ->
          %{job_id: job_id, chunk_id: chunk_id, step_range: chunk["step_range"]}

        _ ->
          %{job_id: job_id, chunk_id: nil, step: max_step(turns)}
      end

    %{
      artifact: parsed[:thought] && String.slice(parsed[:thought], 0, @max_artifact_chars),
      context_ref: ref
    }
  rescue
    _ -> %{artifact: nil, context_ref: nil}
  end

  defp max_step(turns) do
    turns
    |> Enum.map(fn t -> get_in(t, [:meta, :step]) || get_in(t, ["meta", "step"]) end)
    |> Enum.reject(&is_nil/1)
    |> case do
      [] -> nil
      steps -> Enum.max(steps)
    end
  end
end
