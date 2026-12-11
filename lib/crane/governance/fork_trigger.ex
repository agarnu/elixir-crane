# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.ForkTrigger do
  @moduledoc """
  Handles the fork triggers that fire when a phase scope advances to a new epoch. It runs
  three checks in order: open dissents from earlier epochs are refused and forked, actors
  whose merge window was missed in the prior epoch are forked, and holds left unhonored from
  the prior epoch are handed off by fork. Each detected case is appended to the scope's event
  log before its fork is requested, and refused dissents are marked as attended with the
  resulting job or failure. An actor already forked in an earlier step is skipped by later
  steps.
  - handle_advance/4 returns a map with dissent_forks, timeout_forks, and handoff_forks.
  - The :fork_opts option is passed through to PhaseFork.fork_from/3.
  """

  require Logger

  alias Crane.{EventLog, PhaseFork, PhaseInference, PhaseState}

  @spec handle_advance(GenServer.server(), term(), non_neg_integer(), keyword()) ::
          %{dissent_forks: [map()], timeout_forks: [map()], handoff_forks: [map()]}
  def handle_advance(server, scope, new_epoch, opts \\ []) do
    fork_opts = Keyword.get(opts, :fork_opts, [])

    dissent_forks = refused_dissent_forks(server, scope, new_epoch, fork_opts)
    forked_actors = MapSet.new(dissent_forks, & &1.actor)
    timeout_forks = missed_window_forks(server, scope, new_epoch, forked_actors, fork_opts)

    forked_actors =
      Enum.reduce(timeout_forks, forked_actors, fn %{actor: a}, acc -> MapSet.put(acc, a) end)

    handoff_forks = unhonored_hold_forks(server, scope, new_epoch, forked_actors, fork_opts)

    %{dissent_forks: dissent_forks, timeout_forks: timeout_forks, handoff_forks: handoff_forks}
  end

  defp refused_dissent_forks(server, scope, new_epoch, fork_opts) do
    for d <- PhaseState.list_dissents(server, scope, :open), d.epoch < new_epoch do
      EventLog.append("phase:#{scope}", "dissent_refused", %{
        dissent_id: d.dissent_id,
        actor: Map.get(d, :actor),
        dissent_epoch: d.epoch,
        new_epoch: new_epoch
      })

      outcome = PhaseFork.fork_from(:dissent_refused, d, fork_opts)

      attended_by =
        case outcome do
          {:ok, %{job_id: job_id}} -> "fork:#{job_id}"
          {:error, reason} -> "fork_failed:#{reason}"
        end

      :ok = PhaseState.attend_dissent(server, scope, d.dissent_id, attended_by)

      %{
        dissent_id: d.dissent_id,
        actor: Map.get(d, :actor),
        outcome: outcome,
        attended_by: attended_by
      }
    end
  end

  defp missed_window_forks(server, scope, new_epoch, forked_actors, fork_opts) do
    {_epoch, new_phase} = PhaseState.position(server, scope)
    new_idx = PhaseInference.phase_index(new_phase)

    for {actor, mark} <- PhaseState.phases(server, scope),
        mark.epoch == new_epoch - 1,
        PhaseInference.phase_index(mark.phase) < new_idx,
        actor not in forked_actors do
      EventLog.append("phase:#{scope}", "merge_window_missed", %{
        actor: actor,
        mark_epoch: mark.epoch,
        mark_phase: mark.phase,
        new_epoch: new_epoch,
        new_phase: new_phase
      })

      wip = %{
        actor: actor,
        scope: scope,
        epoch: mark.epoch,
        phase: mark.phase,
        artifact: evidence_field(mark, :artifact),
        context_ref: evidence_field(mark, :context_ref)
      }

      %{actor: actor, outcome: PhaseFork.fork_from(:merge_window_missed, wip, fork_opts)}
    end
  end

  defp unhonored_hold_forks(server, scope, new_epoch, forked_actors, fork_opts) do
    marks = PhaseState.phases(server, scope)

    for entry <- PhaseState.take_unhonored_holds(server, scope, new_epoch - 1),
        entry.actor not in forked_actors do
      EventLog.append("phase:#{scope}", "hold_budget_handoff", %{
        actor: entry.actor,
        gate: entry.gate,
        reason: entry.reason,
        hold_epoch: entry.epoch,
        new_epoch: new_epoch
      })

      mark = Map.get(marks, entry.actor)

      hold_note =
        case entry.reason do
          nil -> "unhonored hold (#{entry.gate})"
          reason -> "unhonored hold (#{entry.gate}): #{reason}"
        end

      artifact =
        case mark && evidence_field(mark, :artifact) do
          nil -> hold_note
          art -> "#{art} — #{hold_note}"
        end

      wip = %{
        actor: entry.actor,
        scope: scope,
        epoch: entry.epoch,
        phase: (mark && mark.phase) || :exploration,
        artifact: artifact,
        context_ref: mark && evidence_field(mark, :context_ref)
      }

      %{
        actor: entry.actor,
        gate: entry.gate,
        reason: entry.reason,
        outcome: PhaseFork.fork_from(:merge_window_missed, wip, fork_opts)
      }
    end
  end

  defp evidence_field(%{evidence: %{} = evidence}, key), do: Map.get(evidence, key)
  defp evidence_field(_mark, _key), do: nil
end
