# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GrantGuard do
  @moduledoc """
  Watches standing grants issued by the engine and flags suspicious patterns. It keeps a
  sliding window of recent grants and evaluates configurable trigger rules for self-dealing
  grants to orchestrator beneficiaries, issuance bursts, and repeated grants to one
  beneficiary. When a rule trips, it triggers an audit and, in enforce mode, proposes a human
  escalation; in observe mode it only records what it would have proposed. Events are emitted
  to the grant guard stream, and the ledger and event log serve as fallbacks when the audit or
  ledger services are unreachable.
  - note_grant/2 records a grant payload asynchronously
  - status/1 returns the mode, rules, recent grant count, and tripped state
  - set_mode/2 switches between :observe and :enforce
  - configure/2 replaces the trigger rules
  - reset/1 clears recorded grants and trip state
  """

  use GenServer

  use Crane.Introspectable,
    name: "grant_guard",
    summary: "grant watch: standing grants in force and their expiries",
    via: :status

  require Logger

  @stream "grant:guard"
  @issuing_authority "orchestrator:engine"

  @default_trigger_rules [
    %{
      name: :self_dealing,
      kind: :self_dealing,
      description: "the orchestrator granted to itself — audit every occurrence"
    },
    %{
      name: :issuance_burst_1h,
      kind: :issuance_burst,
      count: 5,
      window_ms: 3_600_000,
      description: "5+ grants issued within 1 hour"
    },
    %{
      name: :issuance_burst_24h,
      kind: :issuance_burst,
      count: 10,
      window_ms: 86_400_000,
      description: "10+ grants issued within 24 hours"
    },
    %{
      name: :beneficiary_concentration_24h,
      kind: :beneficiary_concentration,
      count: 3,
      window_ms: 86_400_000,
      description: "same beneficiary: 3+ grants within 24 hours"
    }
  ]

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def note_grant(server \\ __MODULE__, payload) when is_map(payload) do
    GenServer.cast(server, {:grant, payload, now_ms()})
    :ok
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def set_mode(server \\ __MODULE__, mode) when mode in [:observe, :enforce] do
    GenServer.call(server, {:set_mode, mode})
  end

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  def configure(server \\ __MODULE__, params) when is_map(params) do
    GenServer.call(server, {:configure, params})
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       mode: Keyword.get(opts, :mode, Application.get_env(:crane, :grant_guard_mode, :observe)),
       rules: Keyword.get(opts, :rules, @default_trigger_rules),
       grants: [],
       tripped: %{},
       emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
       audit_fn: Keyword.get(opts, :audit_fn, &Crane.AuditGate.start_audit/2),
       propose_fn: Keyword.get(opts, :propose_fn, &Crane.Governance.Ledger.propose/3)
     }}
  end

  @impl true
  def handle_cast({:grant, payload, ts}, state) do
    beneficiary = to_string(payload[:beneficiary] || payload["beneficiary"] || "unknown")

    grants =
      [{beneficiary, payload, ts} | state.grants]
      |> prune(max_window_ms(state.rules), ts)

    state = %{state | grants: grants}
    state = diagnose_and_decide(state, beneficiary, payload, ts)

    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       mode: state.mode,
       rules: state.rules,
       recent_grants: length(state.grants),
       tripped: state.tripped
     }, state}
  end

  def handle_call({:set_mode, mode}, _from, state) do
    Logger.info("[grant_guard] mode -> #{mode}")
    {:reply, :ok, %{state | mode: mode}}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | grants: [], tripped: %{}}}
  end

  def handle_call({:configure, params}, _from, state) do
    rules = Map.get(params, :rules, state.rules)
    {:reply, {:ok, %{rules: rules}}, %{state | rules: rules}}
  end

  defp diagnose_and_decide(state, beneficiary, payload, ts) do
    Enum.reduce(state.rules, state, fn rule, acc ->
      evaluate_rule(acc, rule, beneficiary, payload, ts)
    end)
  end

  defp evaluate_rule(state, %{kind: :self_dealing} = rule, beneficiary, payload, _ts) do
    if String.starts_with?(beneficiary, "orchestrator") do
      act(state, rule, beneficiary, %{
        initiative_id: payload[:initiative_id] || payload["initiative_id"],
        micro_usd: payload[:micro_usd] || payload["micro_usd"],
        requested_by: payload[:requested_by] || payload["requested_by"],
        why: payload[:why] || payload["why"]
      })
    end

    state
  end

  defp evaluate_rule(state, %{kind: :issuance_burst} = rule, _beneficiary, _payload, ts) do
    count = Enum.count(state.grants, fn {_b, _p, g_ts} -> ts - g_ts <= rule.window_ms end)
    already? = Map.get(state.tripped, rule.name, false)

    cond do
      count >= rule.count and not already? ->
        act(state, rule, @issuing_authority, %{count: count, window_ms: rule.window_ms})
        %{state | tripped: Map.put(state.tripped, rule.name, true)}

      count < rule.count and already? ->
        %{state | tripped: Map.put(state.tripped, rule.name, false)}

      true ->
        state
    end
  end

  defp evaluate_rule(state, %{kind: :beneficiary_concentration} = rule, beneficiary, _payload, ts) do
    count =
      Enum.count(state.grants, fn {b, _p, g_ts} ->
        b == beneficiary and ts - g_ts <= rule.window_ms
      end)

    already? = get_in(state.tripped, [rule.name, beneficiary]) || false

    cond do
      count >= rule.count and not already? ->
        act(state, rule, beneficiary, %{count: count, window_ms: rule.window_ms})
        set_tripped(state, rule.name, beneficiary, true)

      count < rule.count and already? ->
        set_tripped(state, rule.name, beneficiary, false)

      true ->
        state
    end
  end

  defp set_tripped(state, rule_name, beneficiary, value) do
    rule_map = state.tripped |> Map.get(rule_name, %{}) |> Map.put(beneficiary, value)
    %{state | tripped: Map.put(state.tripped, rule_name, rule_map)}
  end

  defp act(state, rule, subject, diagnosis) do
    signal = %{rule: rule.name, kind: rule.kind, description: rule.description}
    diagnosis = Map.merge(diagnosis, %{subject: subject, authority: @issuing_authority})
    escalation_subject = %{trigger: "grant_guard", signal: signal, diagnosis: diagnosis}

    trigger_audit(state, rule, diagnosis)

    case state.mode do
      :enforce ->
        emit(state, "tripped", %{signal: signal, diagnosis: diagnosis})
        propose_escalation(state, escalation_subject)

      :observe ->
        emit(state, "would_propose_escalation", %{signal: signal, diagnosis: diagnosis})

        Logger.info(
          "[grant_guard] would propose :escalate_human (observe mode, rule=#{rule.name}, subject=#{subject})"
        )
    end

    :ok
  end

  defp trigger_audit(state, rule, diagnosis) do
    scope = %{
      trigger: "grant_guard",
      rule: rule.name,
      audit_targets: ["system", @issuing_authority],
      diagnosis: diagnosis
    }

    try do
      state.audit_fn.("grant_guard:#{rule.name}", scope: scope)
      emit(state, "audit_gate_triggered", %{rule: rule.name, diagnosis: diagnosis})
    rescue
      e ->
        Logger.warning("[grant_guard] AuditGate unreachable: #{inspect(e)}")
        emit(state, "audit_gate_trigger_failed", %{rule: rule.name, reason: inspect(e)})
    catch
      :exit, reason ->
        Logger.warning("[grant_guard] AuditGate unreachable (exit #{inspect(reason)})")
        emit(state, "audit_gate_trigger_failed", %{rule: rule.name, reason: inspect(reason)})
    end
  end

  defp propose_escalation(state, subject) do
    try do
      case state.propose_fn.(:escalate_human, subject, "grant_guard") do
        {:ok, decision} ->
          emit(state, "escalation_proposed", %{decision_id: decision.id})

        {:error, reason} ->
          Logger.warning("[grant_guard] escalation proposal rejected: #{inspect(reason)}")
      end
    rescue
      e ->
        Logger.warning("[grant_guard] ledger unreachable, EventLog fallback: #{inspect(e)}")
        emit(state, "escalation_proposed", %{subject: subject, fallback: true})
    catch
      :exit, reason ->
        Logger.warning(
          "[grant_guard] ledger unreachable (exit #{inspect(reason)}), EventLog fallback"
        )

        emit(state, "escalation_proposed", %{subject: subject, fallback: true})
    end
  end

  defp emit(state, type, payload) do
    state.emitter.(@stream, type, payload)
  rescue
    e -> Logger.warning("[grant_guard] emit failed (non-fatal): #{Exception.message(e)}")
  end

  defp prune(grants, window_ms, now) do
    Enum.filter(grants, fn {_b, _p, ts} -> now - ts <= window_ms end)
  end

  defp max_window_ms(rules) do
    rules |> Enum.map(&Map.get(&1, :window_ms, 0)) |> Enum.max(fn -> 0 end)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
