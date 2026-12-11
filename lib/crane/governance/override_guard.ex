# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.OverrideGuard do
  @moduledoc """
  Watches override events and flags when they cross configured thresholds. Records attested as
  external authority are only noted and do not count toward thresholds. Other overrides are
  tracked per authority over sliding windows, and rated privilege uses are tracked per holder
  and grant against an expected rate. When a rule trips, the guard triggers an audit and, in
  enforce mode, proposes human escalation; in observe mode it only records what it would have
  proposed.
  - status returns the mode, rules, recent counts, and tripped rules
  - set_mode switches between :observe and :enforce
  - configure replaces the rule list
  - note_override and note_override_at submit override payloads
  - reset clears recorded overrides, rated uses, and tripped state
  """

  use GenServer

  use Crane.Introspectable,
    name: "override_guard",
    summary: "override watch: overrides recorded and any thresholds crossed",
    via: :status

  require Logger

  @stream "override:guard"

  @default_trigger_rules [
    %{
      name: :democratic_reversal,
      kind: :democratic_reversal,
      description:
        "an authority reversed a democratically settled outcome — audit every occurrence"
    },
    %{
      name: :per_authority_burst_1h,
      kind: :per_authority,
      count: 3,
      window_ms: 3_600_000,
      description: "same authority: 3+ overrides within 1 hour"
    },
    %{
      name: :per_authority_burst_24h,
      kind: :per_authority,
      count: 5,
      window_ms: 86_400_000,
      description: "same authority: 5+ overrides within 24 hours"
    },
    %{
      name: :privilege_rate,
      kind: :privilege_rate,
      description:
        "audited uses of one standing grant by one holder above the grant's expected rate " <>
          "(a baseline, not a cap) — trips as privilege_rate_exceeded_<window>"
    }
  ]

  @privilege_rate_prefix "privilege_rate_exceeded_"

  @spec rule_window_ms(String.t() | atom()) :: pos_integer() | nil
  def rule_window_ms(name) do
    case to_string(name) do
      @privilege_rate_prefix <> window ->
        parse_window_ms(window)

      name ->
        Enum.find_value(@default_trigger_rules, fn r ->
          to_string(r.name) == name && Map.get(r, :window_ms)
        end)
    end
  end

  @spec privilege_rate_rule_name(pos_integer()) :: String.t()
  def privilege_rate_rule_name(window_s) when is_integer(window_s) and window_s > 0 do
    label =
      cond do
        rem(window_s, 3_600) == 0 -> "#{div(window_s, 3_600)}h"
        rem(window_s, 60) == 0 -> "#{div(window_s, 60)}m"
        true -> "#{window_s}s"
      end

    @privilege_rate_prefix <> label
  end

  defp parse_window_ms(window) do
    case Integer.parse(window) do
      {n, "h"} when n > 0 -> n * 3_600_000
      {n, "m"} when n > 0 -> n * 60_000
      {n, "s"} when n > 0 -> n * 1_000
      _ -> nil
    end
  end

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def note_override(server \\ __MODULE__, payload) when is_map(payload) do
    GenServer.cast(server, {:override, payload, now_ms()})
    :ok
  end

  def note_override_at(server, payload, ts_ms) when is_map(payload) and is_integer(ts_ms) do
    GenServer.cast(server, {:override, payload, ts_ms})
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
       mode:
         Keyword.get(opts, :mode, Application.get_env(:crane, :override_guard_mode, :observe)),
       rules: Keyword.get(opts, :rules, @default_trigger_rules),
       overrides: [],
       priv_uses: [],
       tripped: %{},
       emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
       audit_fn: Keyword.get(opts, :audit_fn, &Crane.AuditGate.start_audit/2),
       renew_fn: Keyword.get(opts, :renew_fn, &Crane.AuditGate.renew_audit/2),
       propose_fn: Keyword.get(opts, :propose_fn, &Crane.Governance.Ledger.propose/3)
     }}
  end

  @impl true
  def handle_cast({:override, payload, ts}, state) do
    if Crane.Mandate.AuthorityClass.external_record?(payload) do
      {:noreply, note_external(state, payload)}
    else
      observe(state, payload, ts)
    end
  end

  defp observe(state, payload, ts) do
    case expected_rate(payload) do
      {terms, from} -> observe_rated(state, payload, terms, from, ts)
      nil -> observe_burst(state, payload, ts)
    end
  end

  defp observe_rated(state, payload, terms, from, ts) do
    {holder, _from} = principal(payload)
    key = {holder, to_string(payload[:id] || payload["id"] || "unknown")}
    longest = terms |> Enum.map(& &1.window_s) |> Enum.max() |> Kernel.*(1_000)

    uses =
      [{key, payload, ts, longest} | state.priv_uses]
      |> Enum.filter(fn {_k, _p, u_ts, w} -> ts - u_ts <= w end)

    state = %{state | priv_uses: uses}

    state =
      Enum.reduce(state.rules, state, fn
        %{kind: :per_authority}, acc ->
          acc

        %{kind: :privilege_rate}, acc ->
          evaluate_privilege_rate(acc, key, terms, from, payload, ts)

        rule, acc ->
          evaluate_rule(acc, rule, holder, payload, ts)
      end)

    {:noreply, state}
  end

  defp expected_rate(payload) do
    authority = payload[:authority] || payload["authority"]
    holder = payload[:holder] || payload["holder"]
    raw = payload[:expected_rate] || payload["expected_rate"]

    with true <- is_nil(authority) and not is_nil(holder),
         [_ | _] <- raw,
         terms when is_list(terms) <- rate_terms(raw) do
      {terms, to_string(payload[:rate_from] || payload["rate_from"] || "unknown")}
    else
      _ -> nil
    end
  end

  defp rate_terms(raw) do
    Enum.reduce_while(raw, [], fn t, acc ->
      w = is_map(t) && (t[:window_s] || t["window_s"])
      m = is_map(t) && (t[:max] || t["max"])

      if is_integer(w) and w > 0 and is_integer(m) and m > 0,
        do: {:cont, acc ++ [%{window_s: w, max: m}]},
        else: {:halt, nil}
    end)
  end

  defp observe_burst(state, payload, ts) do
    {authority, _from} = principal(payload)

    overrides =
      [{authority, payload, ts} | state.overrides]
      |> prune(max_window_ms(state.rules), ts)

    state = %{state | overrides: overrides}
    state = diagnose_and_decide(state, authority, payload, ts)

    {:noreply, state}
  end

  defp note_external(state, payload) do
    emit(state, "external_authority_noted", %{
      authority: elem(principal(payload), 0),
      pipeline_id: payload[:id] || payload["id"],
      attestation: Crane.Mandate.AuthorityClass.label(payload),
      democratic_reversal:
        payload[:democratic_reversal] || payload["democratic_reversal"] || false
    })

    state
  end

  defp principal(payload) do
    cond do
      a = payload[:authority] || payload["authority"] -> {to_string(a), "authority"}
      h = payload[:holder] || payload["holder"] -> {to_string(h), "holder"}
      true -> {"unknown", "none"}
    end
  end

  defp attestation(payload) do
    label = Crane.Mandate.AuthorityClass.label(payload)

    case {label, principal(payload)} do
      {"unstamped", {holder, "holder"}} ->
        Crane.Mandate.AuthorityClass.label(
          Crane.Mandate.AuthorityClass.attest(holder, :in_system)
        )

      _ ->
        label
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       mode: state.mode,
       rules: state.rules,
       recent_overrides: length(state.overrides),
       recent_rated_privilege_uses: length(state.priv_uses),
       tripped: state.tripped
     }, state}
  end

  def handle_call({:set_mode, mode}, _from, state) do
    Logger.info("[override_guard] mode -> #{mode}")
    {:reply, :ok, %{state | mode: mode}}
  end

  def handle_call(:reset, _from, state) do
    {:reply, :ok, %{state | overrides: [], priv_uses: [], tripped: %{}}}
  end

  def handle_call({:configure, params}, _from, state) do
    rules = Map.get(params, :rules, state.rules)
    {:reply, {:ok, %{rules: rules}}, %{state | rules: rules}}
  end

  defp diagnose_and_decide(state, authority, payload, ts) do
    Enum.reduce(state.rules, state, fn rule, acc ->
      evaluate_rule(acc, rule, authority, payload, ts)
    end)
  end

  defp evaluate_rule(state, %{kind: :democratic_reversal} = rule, authority, payload, _ts) do
    if payload[:democratic_reversal] || payload["democratic_reversal"] do
      act(state, rule, authority, %{
        pipeline_id: payload[:id] || payload["id"],
        previous: payload[:previous] || payload["previous"],
        forced_outcome: payload[:forced_outcome] || payload["forced_outcome"],
        reason: payload[:reason] || payload["reason"],
        attestation: attestation(payload),
        authority_from: elem(principal(payload), 1)
      })
    end

    state
  end

  defp evaluate_rule(state, %{kind: :privilege_rate}, _authority, _payload, _ts), do: state

  defp evaluate_rule(state, %{kind: :per_authority} = rule, authority, payload, ts) do
    count =
      Enum.count(state.overrides, fn {a, _payload, o_ts} ->
        a == authority and ts - o_ts <= rule.window_ms
      end)

    already? = get_in(state.tripped, [rule.name, authority]) || false

    cond do
      count >= rule.count and not already? ->
        act(state, rule, authority, %{
          count: count,
          window_ms: rule.window_ms,
          attestation: attestation(payload),
          authority_from: elem(principal(payload), 1),
          acts: window_acts(state.overrides, authority, rule.window_ms, ts)
        })

        set_tripped(state, rule.name, authority, true)

      count < rule.count and already? ->
        set_tripped(state, rule.name, authority, false)

      already? ->
        renew_audit(state, rule)
        state

      true ->
        state
    end
  end

  defp evaluate_privilege_rate(state, {holder, grant} = key, terms, from, payload, ts) do
    Enum.reduce(terms, state, fn %{window_s: window_s, max: max}, acc ->
      window_ms = window_s * 1_000
      name = privilege_rate_rule_name(window_s)

      in_window = for {^key, p, u_ts, _} <- acc.priv_uses, ts - u_ts <= window_ms, do: p
      count = length(in_window)
      already? = get_in(acc.tripped, [name, key]) || false

      rule = %{
        name: name,
        kind: :privilege_rate,
        window_ms: window_ms,
        description:
          "#{holder}'s uses of #{grant}: more than the expected #{max} within #{window_label(window_s)} " <>
            "(expected rate from #{from}; a baseline, not a cap)"
      }

      cond do
        count > max and not already? ->
          act(acc, rule, holder, %{
            holder: holder,
            privilege: grant,
            count: count,
            window_ms: window_ms,
            max: max,
            expected_rate: terms,
            rate_from: from,
            attestation: attestation(payload),
            authority_from: elem(principal(payload), 1),
            acts:
              in_window
              |> Enum.map(&to_string(&1[:action] || &1["action"] || "unknown"))
              |> Enum.frequencies()
          })

          set_tripped(acc, name, key, true)

        count <= max and already? ->
          set_tripped(acc, name, key, false)

        already? ->
          renew_audit(acc, rule)
          acc

        true ->
          acc
      end
    end)
  end

  defp window_label(window_s),
    do: String.replace_prefix(privilege_rate_rule_name(window_s), @privilege_rate_prefix, "")

  defp window_acts(overrides, authority, window_ms, ts) do
    for {^authority, p, o_ts} <- overrides, ts - o_ts <= window_ms do
      to_string(p[:action] || p["action"] || "pipeline:override")
    end
    |> Enum.frequencies()
  end

  defp renew_audit(state, rule) do
    case Map.get(rule, :window_ms) do
      ttl when is_integer(ttl) and ttl > 0 ->
        renew = Map.get(state, :renew_fn) || (&Crane.AuditGate.renew_audit/2)
        renew.("override_guard:#{rule.name}", ttl)

      _ ->
        :ok
    end
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp set_tripped(state, rule_name, authority, value) do
    rule_map = state.tripped |> Map.get(rule_name, %{}) |> Map.put(authority, value)
    %{state | tripped: Map.put(state.tripped, rule_name, rule_map)}
  end

  defp act(state, rule, authority, diagnosis) do
    signal = %{rule: rule.name, kind: rule.kind, description: rule.description}
    diagnosis = Map.put(diagnosis, :authority, authority)
    subject = %{trigger: "override_guard", signal: signal, diagnosis: diagnosis}

    trigger_audit(state, rule, authority, diagnosis)

    case state.mode do
      :enforce ->
        emit(state, "tripped", %{signal: signal, diagnosis: diagnosis})
        propose_escalation(state, subject)

      :observe ->
        emit(state, "would_propose_escalation", %{signal: signal, diagnosis: diagnosis})

        Logger.info(
          "[override_guard] would propose :escalate_human (observe mode, rule=#{rule.name}, authority=#{authority})"
        )
    end

    :ok
  end

  defp trigger_audit(state, rule, authority, diagnosis) do
    scope = %{
      trigger: "override_guard",
      rule: rule.name,
      audit_targets: ["system", authority],
      diagnosis: diagnosis
    }

    try do
      state.audit_fn.("override_guard:#{rule.name}",
        scope: scope,
        ttl_ms: Map.get(rule, :window_ms)
      )

      emit(state, "audit_gate_triggered", %{rule: rule.name, diagnosis: diagnosis})
    rescue
      e ->
        Logger.warning("[override_guard] AuditGate unreachable: #{inspect(e)}")
        emit(state, "audit_gate_trigger_failed", %{rule: rule.name, reason: inspect(e)})
    catch
      :exit, reason ->
        Logger.warning("[override_guard] AuditGate unreachable (exit #{inspect(reason)})")
        emit(state, "audit_gate_trigger_failed", %{rule: rule.name, reason: inspect(reason)})
    end
  end

  defp propose_escalation(state, subject) do
    try do
      case state.propose_fn.(:escalate_human, subject, "override_guard") do
        {:ok, decision} ->
          emit(state, "escalation_proposed", %{decision_id: decision.id})

        {:error, reason} ->
          Logger.warning("[override_guard] escalation proposal rejected: #{inspect(reason)}")
      end
    rescue
      e ->
        Logger.warning("[override_guard] ledger unreachable, EventLog fallback: #{inspect(e)}")
        emit(state, "escalation_proposed", %{subject: subject, fallback: true})
    catch
      :exit, reason ->
        Logger.warning(
          "[override_guard] ledger unreachable (exit #{inspect(reason)}), EventLog fallback"
        )

        emit(state, "escalation_proposed", %{subject: subject, fallback: true})
    end
  end

  defp emit(state, type, payload) do
    state.emitter.(@stream, type, payload)
  rescue
    e -> Logger.warning("[override_guard] emit failed (non-fatal): #{Exception.message(e)}")
  end

  defp prune(overrides, window_ms, now) do
    Enum.filter(overrides, fn {_a, _p, ts} -> now - ts <= window_ms end)
  end

  defp max_window_ms(rules) do
    rules |> Enum.map(&Map.get(&1, :window_ms, 0)) |> Enum.max(fn -> 0 end)
  end

  defp now_ms, do: System.monotonic_time(:millisecond)
end
