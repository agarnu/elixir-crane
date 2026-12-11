# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.KillGuard do
  @moduledoc """
  Watches for runaway job termination. The process records kill events with the killer's role
  and job id, keeps a sliding window of recent kills, and checks them against trigger rules: a
  per-killer burst rule and a global rule that trips when kills exceed a set share of the jobs
  active before the burst. When a rule trips, it starts an audit through the audit gate, then
  either records that it would propose a human escalation (observe mode) or appends the trip
  and proposes escalation to the governance ledger (enforce mode). Trip state is tracked per
  rule and per killer and clears when counts fall back below thresholds.
  - note_kill/3 records a kill by killer role, job id, and optional reason.
  - set_mode/1 switches between :observe and :enforce.
  - configure/1 replaces the trigger rules; reset/0 clears recorded kills and trip state.
  - status/0 reports mode, rules, recent kill count, and trip state.
  """

  use GenServer

  use Crane.Introspectable,
    name: "kill_guard",
    summary: "job-termination guard: what it is watching and what it has stopped",
    via: :status

  require Logger

  alias Crane.EventLog

  @default_trigger_rules [
    %{
      name: :per_killer_burst_1m,
      kind: :per_killer,
      count: 3,
      window_ms: 60_000,
      description: "same killer: 3+ kills within 1 minute"
    },
    %{
      name: :per_killer_burst_10m,
      kind: :per_killer,
      count: 5,
      window_ms: 600_000,
      description: "same killer: 5+ kills within 10 minutes"
    },
    %{
      name: :per_killer_burst_1h,
      kind: :per_killer,
      count: 10,
      window_ms: 3_600_000,
      description: "same killer: 10+ kills within 1 hour"
    },
    %{
      name: :global_wipeout,
      kind: :global_percentage,
      pct: 0.5,
      window_ms: 3_600_000,
      min_baseline: 4,
      description:
        "any killer(s): kills exceed 50% of jobs active before the burst, within 1 hour"
    }
  ]

  @spec rule_window_ms(String.t() | atom()) :: pos_integer() | nil
  def rule_window_ms(name) do
    Enum.find_value(@default_trigger_rules, fn r ->
      to_string(r.name) == to_string(name) && Map.get(r, :window_ms)
    end)
  end

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def note_kill(killer_role, job_id, reason \\ nil) do
    GenServer.cast(__MODULE__, {:kill, killer_role, job_id, reason, now_ms()})
  end

  def status, do: GenServer.call(__MODULE__, :status)

  def set_mode(mode) when mode in [:observe, :enforce] do
    GenServer.call(__MODULE__, {:set_mode, mode})
  end

  def reset, do: GenServer.call(__MODULE__, :reset)

  def configure(params) when is_map(params) do
    GenServer.call(__MODULE__, {:configure, params})
  end

  @impl true
  def init(opts) do
    rules = Keyword.get(opts, :rules, @default_trigger_rules)
    mode = Keyword.get(opts, :mode, Application.get_env(:crane, :kill_guard_mode, :observe))

    {:ok,
     %{
       mode: mode,
       rules: rules,
       kills: [],
       tripped: %{per_killer: %{}, global: %{}}
     }}
  end

  @impl true
  def handle_cast({:kill, killer_role, job_id, reason, ts}, state) do
    kills =
      [{killer_role, job_id, reason, ts} | state.kills]
      |> prune(max_window_ms(state.rules), ts)

    state = %{state | kills: kills}
    state = diagnose_and_decide(state, killer_role, ts)

    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       mode: state.mode,
       rules: state.rules,
       recent_kills: length(state.kills),
       tripped: state.tripped
     }, state}
  end

  @impl true
  def handle_call({:set_mode, mode}, _from, state) do
    Logger.info("[kill_guard] mode -> #{mode}")
    {:reply, :ok, %{state | mode: mode}}
  end

  @impl true
  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | kills: [], tripped: %{per_killer: %{}, global: %{}}}}
  end

  @impl true
  def handle_call({:configure, params}, _from, state) do
    rules = Map.get(params, :rules, state.rules)
    {:reply, {:ok, %{rules: rules}}, %{state | rules: rules}}
  end

  defp diagnose_and_decide(state, killer_role, ts) do
    state
    |> evaluate_per_killer_rules(killer_role, ts)
    |> evaluate_global_rules(ts)
  end

  defp evaluate_per_killer_rules(state, killer_role, ts) do
    state.rules
    |> Enum.filter(&(&1.kind == :per_killer))
    |> Enum.reduce(state, fn rule, acc -> evaluate_per_killer_rule(acc, rule, killer_role, ts) end)
  end

  defp evaluate_per_killer_rule(state, rule, killer_role, ts) do
    count =
      Enum.count(state.kills, fn {role, _job_id, _reason, kill_ts} ->
        role == killer_role and ts - kill_ts <= rule.window_ms
      end)

    already_tripped? = per_killer_tripped?(state, rule.name, killer_role)

    cond do
      count >= rule.count and not already_tripped? ->
        act(state, rule, %{killer_role: killer_role, count: count, window_ms: rule.window_ms})
        set_per_killer_tripped(state, rule.name, killer_role, true)

      count < rule.count and already_tripped? ->
        set_per_killer_tripped(state, rule.name, killer_role, false)

      already_tripped? ->
        renew_audit(rule)
        state

      true ->
        state
    end
  end

  defp evaluate_global_rules(state, ts) do
    state.rules
    |> Enum.filter(&(&1.kind == :global_percentage))
    |> Enum.reduce(state, fn rule, acc -> evaluate_global_rule(acc, rule, ts) end)
  end

  defp evaluate_global_rule(state, rule, ts) do
    kills_in_window =
      Enum.count(state.kills, fn {_role, _job_id, _reason, kill_ts} ->
        ts - kill_ts <= rule.window_ms
      end)

    currently_active = active_job_count()
    baseline = currently_active + kills_in_window
    min_baseline = Map.get(rule, :min_baseline, 1)
    pct = if baseline == 0, do: 0.0, else: kills_in_window / baseline

    already_tripped? = global_tripped?(state, rule.name)

    cond do
      baseline < min_baseline ->
        state

      pct > rule.pct and not already_tripped? ->
        act(state, rule, %{
          kills_in_window: kills_in_window,
          currently_active: currently_active,
          baseline: baseline,
          pct: pct,
          window_ms: rule.window_ms
        })

        set_global_tripped(state, rule.name, true)

      pct <= rule.pct and already_tripped? ->
        set_global_tripped(state, rule.name, false)

      already_tripped? ->
        renew_audit(rule)
        state

      true ->
        state
    end
  end

  defp renew_audit(rule) do
    case Map.get(rule, :window_ms) do
      ttl when is_integer(ttl) and ttl > 0 ->
        Crane.AuditGate.renew_audit("kill_guard:#{rule.name}", ttl)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp per_killer_tripped?(state, rule_name, killer_role) do
    state.tripped.per_killer
    |> Map.get(rule_name, %{})
    |> Map.get(killer_role, false)
  end

  defp set_per_killer_tripped(state, rule_name, killer_role, value) do
    rule_map =
      state.tripped.per_killer
      |> Map.get(rule_name, %{})
      |> Map.put(killer_role, value)

    put_in(state, [Access.key(:tripped), Access.key(:per_killer), rule_name], rule_map)
  end

  defp global_tripped?(state, rule_name), do: Map.get(state.tripped.global, rule_name, false)

  defp set_global_tripped(state, rule_name, value) do
    put_in(state, [Access.key(:tripped), Access.key(:global), rule_name], value)
  end

  defp active_job_count do
    length(Crane.JobQueue.running())
  rescue
    e ->
      Crane.FailSoft.record("kill_guard.active_job_count", e)
      0
  catch
    kind, reason ->
      Crane.FailSoft.record("kill_guard.active_job_count", {kind, reason})
      0
  end

  defp act(state, rule, diagnosis) do
    signal = %{rule: rule.name, kind: rule.kind, description: rule.description}
    subject = %{trigger: "kill_guard", signal: signal, diagnosis: diagnosis}

    trigger_audit_gate(rule, diagnosis)

    case state.mode do
      :enforce ->
        EventLog.append("kill:guard", "tripped", %{signal: signal, diagnosis: diagnosis})
        propose_escalation(subject)

      :observe ->
        EventLog.append("kill:guard", "would_propose_escalation", %{
          signal: signal,
          diagnosis: diagnosis
        })

        Logger.info(
          "[kill_guard] would propose :escalate_human (observe mode, rule=#{rule.name}, diagnosis=#{inspect(diagnosis)})"
        )
    end

    :ok
  end

  defp trigger_audit_gate(rule, diagnosis) do
    scope = %{trigger: "kill_guard", rule: rule.name, diagnosis: diagnosis}

    try do
      Crane.AuditGate.start_audit("kill_guard:#{rule.name}",
        scope: scope,
        ttl_ms: Map.get(rule, :window_ms)
      )

      EventLog.append("kill:guard", "audit_gate_triggered", %{
        rule: rule.name,
        diagnosis: diagnosis
      })
    rescue
      e ->
        Logger.warning(
          "[kill_guard] AuditGate unreachable, could not auto-start audit: #{inspect(e)}"
        )

        EventLog.append("kill:guard", "audit_gate_trigger_failed", %{
          rule: rule.name,
          reason: inspect(e)
        })
    catch
      :exit, exit_reason ->
        Logger.warning(
          "[kill_guard] AuditGate unreachable (exit #{inspect(exit_reason)}), could not auto-start audit"
        )

        EventLog.append("kill:guard", "audit_gate_trigger_failed", %{
          rule: rule.name,
          reason: inspect(exit_reason)
        })
    end
  end

  defp propose_escalation(subject) do
    try do
      case Crane.Governance.Ledger.propose(:escalate_human, subject, "kill_guard") do
        {:ok, decision} ->
          EventLog.append("kill:guard", "escalation_proposed", %{decision_id: decision.id})

        {:error, reason} ->
          Logger.warning("[kill_guard] escalation proposal rejected: #{inspect(reason)}")
      end
    rescue
      e ->
        Logger.warning(
          "[kill_guard] governance ledger unreachable, falling back to EventLog: #{inspect(e)}"
        )

        EventLog.append("kill:guard", "escalation_proposed", %{subject: subject, fallback: true})
    catch
      :exit, exit_reason ->
        Logger.warning(
          "[kill_guard] governance ledger unreachable (exit #{inspect(exit_reason)}), falling back to EventLog"
        )

        EventLog.append("kill:guard", "escalation_proposed", %{subject: subject, fallback: true})
    end
  end

  defp prune(kills, window_ms, now) do
    Enum.filter(kills, fn {_role, _job_id, _reason, ts} -> now - ts <= window_ms end)
  end

  defp max_window_ms(rules), do: rules |> Enum.map(& &1.window_ms) |> Enum.max(fn -> 0 end)

  defp now_ms, do: System.monotonic_time(:millisecond)
end
