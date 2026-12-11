# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.PhaseState do
  @moduledoc """
  Holds the phase state of work scopes as a GenServer. For each scope it tracks the current
  epoch and phase, each actor's latest phase mark, and a stimulus accumulator that decides
  when a phase transition fires. It also tracks holds that let an actor defer a pending
  transition within a budget, dissent records and whether they have been attended, completion
  authority, and an append-only history of every change, which is passed to an optional
  emitter. Forward transitions come from marks, backward transitions only from apply_reopen,
  and the public reopen/3 always returns :governance_required. Thresholds adapt through
  feedback and cycle rolls.
  - mark/6 records a phase mark and may advance the epoch once the stimulus threshold is
    crossed.
  - hold/4 requests deferral of a pending transition, honored only within the hold budget and
    only for a stated reason or a stranded actor.
  - roll_cycle/2 moves a decision-phase scope back to exploration in a new epoch.
  - record_dissent/3 and attend_dissent/4 track dissent records as open or attended.
  - register_complete/3 records completion once per scope. The hold budget is read from the
    phase_hold_budget config key.
  """

  use GenServer

  alias Crane.PhaseInference
  alias Crane.Governance.StimulusLaw

  @kinds [:self_report, :inferred, :artifact]
  @valid_phases [:exploration, :coordination, :exploitation, :checking, :decision]
  @default_hold_budget 4
  @max_hold_reason_chars 300

  def hold_budget, do: Application.get_env(:crane, :phase_hold_budget, @default_hold_budget)

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name)
    gen_opts = if name, do: [name: name], else: []
    GenServer.start_link(__MODULE__, opts, gen_opts)
  end

  def mark(server, scope, actor, phase, kind, evidence \\ nil)
      when kind in @kinds and phase in @valid_phases do
    GenServer.call(server, {:mark, scope, actor, phase, kind, evidence})
  end

  def position(server, scope), do: GenServer.call(server, {:position, scope})

  def epoch(server, scope), do: elem(position(server, scope), 0)

  def phases(server, scope), do: GenServer.call(server, {:phases, scope})

  def reopen(_server, _scope, _phase), do: {:error, :governance_required}

  def pressure(server, scope), do: GenServer.call(server, {:pressure, scope})

  def hold(server, scope, actor, reason \\ nil),
    do: GenServer.call(server, {:hold, scope, actor, reason})

  def hold_status(server, scope, actor),
    do: GenServer.call(server, {:hold_status, scope, actor})

  def take_unhonored_holds(server, scope, closing_epoch),
    do: GenServer.call(server, {:take_unhonored_holds, scope, closing_epoch})

  def roll_cycle(server, scope), do: GenServer.call(server, {:roll_cycle, scope})

  def apply_reopen(server, scope, phase, decision_id)
      when phase in @valid_phases and is_binary(decision_id) do
    GenServer.call(server, {:apply_reopen, scope, phase, decision_id})
  end

  def feedback(server, scope, outcome) when outcome in [:clean, :reopened] do
    GenServer.call(server, {:feedback, scope, outcome})
  end

  def record_dissent(server, scope, attrs), do: GenServer.call(server, {:dissent, scope, attrs})

  def list_dissents(server, scope, status \\ :all),
    do: GenServer.call(server, {:list_dissents, scope, status})

  def attend_dissent(server, scope, dissent_id, attended_by) do
    GenServer.call(server, {:attend_dissent, scope, dissent_id, attended_by})
  end

  def register_complete(server, scope, authority) when is_map(authority),
    do: GenServer.call(server, {:register_complete, scope, authority})

  def completion(server, scope), do: GenServer.call(server, {:completion, scope})

  def history(server, scope), do: GenServer.call(server, {:history, scope})

  @impl true
  def init(opts) do
    emitter = Keyword.get(opts, :emitter, fn _stream, _type, _payload -> :ok end)
    {:ok, %{scopes: %{}, emitter: emitter}}
  end

  @impl true
  def handle_call({:mark, scope, actor, phase, kind, evidence}, _from, state) do
    _ = PhaseInference.phase_index(phase)
    s = scope_state(state, scope)

    cur_idx = PhaseInference.phase_index(s.phase)
    idx = PhaseInference.phase_index(phase)

    mismatch_turns =
      if idx < cur_idx do
        (get_in(s.actors, [actor, :mismatch_turns]) || 0) + 1
      else
        0
      end

    mark = %{
      actor: actor,
      phase: phase,
      epoch: s.epoch,
      kind: kind,
      evidence: evidence,
      mismatch_turns: mismatch_turns,
      at: now()
    }

    s = %{s | actors: Map.put(s.actors, actor, mark)}
    s = log(s, state, scope, "phase_mark", mark)

    s =
      if idx > cur_idx do
        law = StimulusLaw.support(law_of(s))
        %{s | s_adv: law.s, ahead: [phase | s.ahead]}
      else
        %{s | s_adv: StimulusLaw.decay(law_of(s)).s}
      end

    if StimulusLaw.fires?(law_of(s)) and s.ahead != [] do
      target = modal_nearest(s.ahead)
      new_epoch = s.epoch + 1

      s = %{s | epoch: new_epoch, phase: target, s_adv: 0.0, ahead: []}

      s =
        log(s, state, scope, "epoch_advanced", %{
          to_epoch: new_epoch,
          to_phase: target,
          trigger: %{law: "response_threshold", theta: s.theta}
        })

      {:reply, {:ok, {:epoch_advanced, new_epoch, target}}, put_scope(state, scope, s)}
    else
      {:reply, {:ok, :marked}, put_scope(state, scope, s)}
    end
  end

  def handle_call({:position, scope}, _from, state) do
    s = scope_state(state, scope)
    {:reply, {s.epoch, s.phase}, state}
  end

  def handle_call({:pressure, scope}, _from, state) do
    s = scope_state(state, scope)
    law = law_of(s)

    imminent = StimulusLaw.imminent?(law) and s.ahead != []
    target = if s.ahead != [], do: modal_nearest(s.ahead)

    {:reply, %{s_adv: s.s_adv, theta: s.theta, imminent: imminent, target: target}, state}
  end

  def handle_call({:hold, scope, actor, reason}, _from, state) do
    s = scope_state(state, scope)
    budget = hold_budget()
    reason = normalize_reason(reason)
    hs = Map.get(s.hold_state, actor, %{used: 0, unhonored: nil})
    target = if s.ahead != [], do: modal_nearest(s.ahead)

    {honored?, gate, hs} =
      cond do
        target == nil ->
          {false, :no_pending_transition, hs}

        hs.used >= budget ->
          {false, :budget_exhausted, latch_unhonored(hs, s.epoch, reason, :budget_exhausted)}

        stranded?(s, actor, target) ->
          {true, :stranded, %{hs | used: hs.used + 1}}

        is_binary(reason) ->
          {true, :reasoned_exploration, %{hs | used: hs.used + 1}}

        true ->
          {false, :no_corroboration, latch_unhonored(hs, s.epoch, reason, :no_corroboration)}
      end

    s = if honored?, do: %{s | s_adv: StimulusLaw.rebate(law_of(s)).s}, else: s
    s = %{s | hold_state: Map.put(s.hold_state, actor, hs)}

    result = %{
      honored: honored?,
      gate: gate,
      s_adv: s.s_adv,
      theta: s.theta,
      holds_used: hs.used,
      hold_budget: budget,
      reason: reason
    }

    s =
      log(
        s,
        state,
        scope,
        "phase_hold",
        Map.merge(result, %{actor: actor, epoch: s.epoch, at: now()})
      )

    {:reply, {:ok, result}, put_scope(state, scope, s)}
  end

  def handle_call({:hold_status, scope, actor}, _from, state) do
    s = scope_state(state, scope)
    used = get_in(s.hold_state, [actor, :used]) || 0
    budget = hold_budget()
    {:reply, %{used: used, budget: budget, remaining: max(budget - used, 0)}, state}
  end

  def handle_call({:take_unhonored_holds, scope, closing_epoch}, _from, state) do
    s = scope_state(state, scope)

    {taken, hold_state} =
      Enum.reduce(s.hold_state, {[], %{}}, fn {actor, hs}, {taken, acc} ->
        case hs.unhonored do
          %{epoch: ^closing_epoch} = u ->
            {[Map.put(u, :actor, actor) | taken], Map.put(acc, actor, %{hs | unhonored: nil})}

          _stale_or_nil ->
            {taken, Map.put(acc, actor, %{hs | unhonored: nil})}
        end
      end)

    {:reply, Enum.reverse(taken), put_scope(state, scope, %{s | hold_state: hold_state})}
  end

  def handle_call({:roll_cycle, scope}, _from, state) do
    s = scope_state(state, scope)

    if s.phase != :decision do
      {:reply, {:error, :cycle_incomplete}, state}
    else
      new_epoch = s.epoch + 1
      theta = StimulusLaw.adapt(law_of(s), :clean).theta

      s = %{
        s
        | epoch: new_epoch,
          phase: :exploration,
          s_adv: 0.0,
          ahead: [],
          theta: theta,
          hold_state: %{}
      }

      s =
        log(s, state, scope, "cycle_rolled", %{
          to_epoch: new_epoch,
          to_phase: :exploration,
          theta: theta
        })

      {:reply, {:ok, {new_epoch, :exploration}}, put_scope(state, scope, s)}
    end
  end

  def handle_call({:phases, scope}, _from, state) do
    {:reply, scope_state(state, scope).actors, state}
  end

  def handle_call({:apply_reopen, scope, phase, decision_id}, _from, state) do
    s = scope_state(state, scope)

    if PhaseInference.phase_index(phase) >= PhaseInference.phase_index(s.phase) do
      {:reply, {:error, :not_a_reopen}, state}
    else
      theta = StimulusLaw.adapt(law_of(s), :reopened).theta
      s = %{s | phase: phase, s_adv: 0.0, ahead: [], theta: theta}

      s =
        log(s, state, scope, "phase_reopened", %{
          epoch: s.epoch,
          to_phase: phase,
          decision_id: decision_id,
          theta: theta
        })

      {:reply, {:ok, {s.epoch, phase}}, put_scope(state, scope, s)}
    end
  end

  def handle_call({:feedback, scope, outcome}, _from, state) do
    s = scope_state(state, scope)

    theta = StimulusLaw.adapt(law_of(s), outcome).theta

    s =
      log(%{s | theta: theta}, state, scope, "advance_feedback", %{outcome: outcome, theta: theta})

    {:reply, {:ok, theta}, put_scope(state, scope, s)}
  end

  def handle_call({:dissent, scope, attrs}, _from, state) do
    s = scope_state(state, scope)

    record =
      attrs
      |> Map.take([:actor, :position, :evidence, :context_ref])
      |> Map.merge(%{
        dissent_id: "dissent-#{s.epoch}-#{System.unique_integer([:positive])}",
        scope: scope,
        epoch: s.epoch,
        phase: s.phase,
        raised_at: now()
      })

    s = %{s | dissents: s.dissents ++ [record]}
    s = log(s, state, scope, "phase_dissent", record)
    {:reply, {:ok, record}, put_scope(state, scope, s)}
  end

  def handle_call({:list_dissents, scope, status}, _from, state) do
    s = scope_state(state, scope)

    dissents =
      s.dissents
      |> Enum.map(fn d -> Map.put(d, :status, dissent_status(s, d.dissent_id)) end)
      |> Enum.filter(fn d -> status == :all or d.status == status end)

    {:reply, dissents, state}
  end

  def handle_call({:attend_dissent, scope, dissent_id, attended_by}, _from, state) do
    s = scope_state(state, scope)

    if Enum.any?(s.dissents, &(&1.dissent_id == dissent_id)) do
      s =
        log(s, state, scope, "dissent_attended", %{
          dissent_id: dissent_id,
          attended_by: attended_by,
          at: now()
        })

      {:reply, :ok, put_scope(state, scope, s)}
    else
      {:reply, {:error, :not_found}, state}
    end
  end

  def handle_call({:register_complete, scope, authority}, _from, state) do
    s = scope_state(state, scope)

    if s.completed do
      {:reply, {:error, :already_complete}, state}
    else
      completed =
        authority
        |> Map.take([:type, :pipeline, :leader, :group, :summary])
        |> Map.merge(%{epoch: s.epoch, phase: s.phase, at: now()})

      s = %{s | completed: completed}
      s = log(s, state, scope, "work_complete", completed)
      {:reply, {:ok, completed}, put_scope(state, scope, s)}
    end
  end

  def handle_call({:completion, scope}, _from, state) do
    {:reply, scope_state(state, scope).completed, state}
  end

  def handle_call({:history, scope}, _from, state) do
    {:reply, scope_state(state, scope).history, state}
  end

  defp new_scope do
    %{
      epoch: 0,
      phase: :exploration,
      s_adv: 0.0,
      theta: StimulusLaw.defaults().theta_init,
      ahead: [],
      actors: %{},
      dissents: [],
      hold_state: %{},
      completed: nil,
      history: []
    }
  end

  defp stranded?(s, actor, target) do
    case Map.get(s.actors, actor) do
      %{epoch: epoch, phase: phase} when epoch == s.epoch ->
        PhaseInference.phase_index(phase) < PhaseInference.phase_index(target)

      _ ->
        false
    end
  end

  defp normalize_reason(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> nil
      r -> String.slice(r, 0, @max_hold_reason_chars)
    end
  end

  defp normalize_reason(_), do: nil

  defp latch_unhonored(hs, epoch, reason, gate),
    do: %{hs | unhonored: %{epoch: epoch, reason: reason, gate: gate, at: now()}}

  defp law_of(s), do: %{s: s.s_adv, theta: s.theta, params: StimulusLaw.defaults()}

  defp scope_state(state, scope), do: Map.get(state.scopes, scope, new_scope())

  defp put_scope(state, scope, s), do: %{state | scopes: Map.put(state.scopes, scope, s)}

  defp log(s, state, scope, type, payload) do
    state.emitter.("phase:#{scope}", type, payload)
    %{s | history: s.history ++ [%{type: type, payload: payload}]}
  end

  defp modal_nearest(ahead) do
    ahead
    |> Enum.frequencies()
    |> Enum.max_by(fn {phase, count} -> {count, -PhaseInference.phase_index(phase)} end)
    |> elem(0)
  end

  defp dissent_status(s, dissent_id) do
    attended? =
      Enum.any?(s.history, fn
        %{type: "dissent_attended", payload: %{dissent_id: ^dissent_id}} -> true
        _ -> false
      end)

    if attended?, do: :attended, else: :open
  end

  defp now, do: DateTime.utc_now() |> DateTime.to_iso8601()
end
