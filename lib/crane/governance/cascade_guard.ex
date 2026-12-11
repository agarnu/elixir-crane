# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.CascadeGuard do
  @moduledoc """
  Guards against runaway multiplication of spawned work by tracking enqueue rates and reported
  detection signals, grouped by correlation root. When corroborated signals or an expectation
  overrun point at specific roots, it places a hold on new spawns for those roots, arms a
  time-limited auto-release, and proposes an escalation for review. It runs in observe or
  enforce mode, re-checks for an existing hold after a restart, and records its decisions to
  an event stream.
  - note_enqueue/3,4: records a spawn and may raise a spawn_rate signal.
  - note_signal/2,3: records a detection of a known kind.
  - status/1: reports mode, signals, and holds in force.
  - set_mode/2: switches between :observe and :enforce.
  - reset/1: clears signals, enqueue history, and any hold.
  """

  use GenServer

  use Crane.Introspectable,
    name: "cascade_guard",
    summary: "runaway-multiplication guard: mode, detections, holds in force",
    via: :status

  require Logger

  alias Crane.Governance.EdgeExemption

  @stream "cascade:guard"

  @signal_window_ms 10 * 60_000
  @spawn_rate_per_min 12
  @spawn_rate_cooldown_ms 60_000
  @hold_ttl_ms 30 * 60_000
  @enqueue_ring_max 400
  @recover_retry_ms 5_000
  @recover_attempts 12

  @signal_kinds [
    :spawn_rate,
    :degenerate_spawns,
    :expectation_exceeded,
    :budget_velocity,
    :fork_suppressed
  ]

  def start_link(opts \\ []) do
    {name, opts} = Keyword.pop(opts, :name, __MODULE__)
    opts = Keyword.put_new(opts, :recover_hold, name == __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  def note_enqueue(correlation_root, channel),
    do: note_enqueue(__MODULE__, correlation_root, channel, %{})

  def note_enqueue(server, correlation_root, channel),
    do: note_enqueue(server, correlation_root, channel, %{})

  def note_enqueue(server, correlation_root, channel, descriptor) do
    GenServer.cast(server, {:enqueue, correlation_root, channel, descriptor, now_ms()})
    :ok
  end

  def note_signal(server \\ __MODULE__, kind, info) when kind in @signal_kinds and is_map(info) do
    GenServer.cast(server, {:signal, kind, info, now_ms()})
    :ok
  end

  def status(server \\ __MODULE__), do: GenServer.call(server, :status)

  def set_mode(server \\ __MODULE__, mode) when mode in [:observe, :enforce] do
    GenServer.call(server, {:set_mode, mode})
  end

  def note_released(server \\ __MODULE__, info) when is_map(info) do
    GenServer.cast(server, {:released, info})
  end

  def reset(server \\ __MODULE__), do: GenServer.call(server, :reset)

  @impl true
  def init(opts) do
    state = %{
      mode: Keyword.get(opts, :mode, Application.get_env(:crane, :cascade_guard_mode, :enforce)),
      signals: [],
      enqueues: [],
      last_rate_signal: nil,
      tripped_at: nil,
      hold: nil,
      emitter: Keyword.get(opts, :emitter, &Crane.EventLog.append/3),
      hold_fn: Keyword.get(opts, :hold_fn, &Crane.AuditGate.hold_correlations/2),
      release_fn: Keyword.get(opts, :release_fn, &Crane.AuditGate.release_correlations/1),
      propose_fn: Keyword.get(opts, :propose_fn, &Crane.Governance.Ledger.propose/3),
      require_fn: Keyword.get(opts, :require_fn, &Crane.Mandate.Gate.require/4),
      interactive_fn: Keyword.get(opts, :interactive_fn, &interactive?/1),
      gate_status_fn: Keyword.get(opts, :gate_status_fn, &Crane.AuditGate.status/0),
      recover_retry_ms: Keyword.get(opts, :recover_retry_ms, @recover_retry_ms),
      recover_attempts: Keyword.get(opts, :recover_attempts, @recover_attempts)
    }

    if Keyword.get(opts, :recover_hold, false),
      do: {:ok, state, {:continue, :recover_hold}},
      else: {:ok, state}
  end

  @impl true
  def handle_continue(:recover_hold, state), do: {:noreply, recover_hold(state, 1)}

  @impl true
  def handle_cast({:released, info}, state) do
    by = info["cleared_by"] || info[:cleared_by]

    cond do
      state.hold == nil ->
        {:noreply, state}

      by == "cascade_guard:ttl" ->
        {:noreply, state}

      true ->
        case safe_gate_status(state) do
          %{cascade_active: false} ->
            if state.hold.timer, do: Process.cancel_timer(state.hold.timer)

            emit(state, "hold_released_externally", %{
              roots: MapSet.to_list(state.hold.roots),
              cleared_by: by,
              held_for_ms: now_ms() - state.hold.since
            })

            Logger.warning(
              "[cascade_guard] hold released by #{inspect(by)} — dropping the guard's hold record"
            )

            {:noreply, %{state | hold: nil}}

          _ ->
            {:noreply, state}
        end
    end
  end

  @impl true
  def handle_cast({:enqueue, root, channel, descriptor, ts}, state) do
    if state.interactive_fn.(channel) and EdgeExemption.edge?(descriptor) do
      {:noreply, state}
    else
      enqueues = [{root, ts} | state.enqueues] |> Enum.take(@enqueue_ring_max)
      state = %{state | enqueues: enqueues}

      recent = Enum.take_while(enqueues, fn {_r, t} -> ts - t <= 60_000 end)

      if length(recent) >= spawn_rate_per_min() and
           past?(state.last_rate_signal, ts, @spawn_rate_cooldown_ms) do
        roots =
          recent
          |> Enum.map(&elem(&1, 0))
          |> Enum.reject(&is_nil/1)
          |> Enum.frequencies()
          |> Enum.filter(fn {_r, n} -> n >= 3 end)
          |> Enum.map(&elem(&1, 0))

        state = %{state | last_rate_signal: ts}

        {:noreply, add_signal(state, :spawn_rate, %{per_min: length(recent), roots: roots}, ts)}
      else
        {:noreply, state}
      end
    end
  end

  def handle_cast({:signal, kind, info, ts}, state) do
    {:noreply, add_signal(state, kind, info, ts)}
  end

  @impl true
  def handle_call(:status, _from, state) do
    {:reply,
     %{
       mode: state.mode,
       signals: Enum.map(state.signals, fn {kind, info, _ts} -> %{kind: kind, info: info} end),
       hold_active: state.hold != nil,
       hold_roots: if(state.hold, do: MapSet.to_list(state.hold.roots), else: []),
       hold_self_releases_in_ms: hold_remaining_ms(state.hold),
       hold_ttl_ms: hold_ttl_ms(),
       hold_recovered: (state.hold && Map.get(state.hold, :recovered)) || false,
       enqueues_last_minute: Enum.count(state.enqueues, fn {_r, t} -> now_ms() - t <= 60_000 end)
     }, state}
  end

  def handle_call({:set_mode, mode}, _from, state) do
    Logger.warning("[cascade_guard] mode -> #{mode}")
    {:reply, :ok, %{state | mode: mode}}
  end

  def handle_call(:reset, _from, state) do
    if state.hold && state.hold.timer, do: Process.cancel_timer(state.hold.timer)

    {:reply, :ok,
     %{state | signals: [], enqueues: [], hold: nil, last_rate_signal: nil, tripped_at: nil}}
  end

  @impl true
  def handle_info({:recover_hold, attempt}, state), do: {:noreply, recover_hold(state, attempt)}

  def handle_info(:hold_ttl, state) do
    case state.hold do
      nil ->
        {:noreply, state}

      hold ->
        result = safe_release(state, "cascade_guard:ttl")

        emit(state, "hold_ttl_released", %{
          roots: MapSet.to_list(hold.roots),
          held_for_ms: now_ms() - hold.since,
          release: inspect(result),
          escalation: Map.get(hold, :escalation, 0),
          recovered: Map.get(hold, :recovered, false)
        })

        Logger.warning("[cascade_guard] hold TTL expired — released #{inspect(result)}")
        last = %{roots: hold.roots, at: now_ms(), escalation: Map.get(hold, :escalation, 0)}
        {:noreply, %{state | hold: nil} |> Map.put(:last_release, last)}
    end
  end

  defp add_signal(state, kind, info, ts) do
    emit(state, "signal", %{kind: kind, info: safe_info(info)})

    signals =
      [{kind, info, ts} | state.signals]
      |> Enum.filter(fn {_k, _i, t} -> ts - t <= signal_window_ms() end)

    state = %{state | signals: signals}
    decide(state, kind, ts)
  end

  defp decide(state, latest_kind, ts) do
    kinds = state.signals |> Enum.map(&elem(&1, 0)) |> Enum.uniq()

    cond do
      latest_kind == :expectation_exceeded ->
        act(state, :descendant_overrun, ts)

      length(kinds -- [:expectation_exceeded]) >= 2 and corroborated?(state.signals) ->
        act(state, :combined, ts)

      length(kinds -- [:expectation_exceeded]) >= 2 ->
        emit(state, "signals_uncorroborated", %{
          kinds: kinds,
          roots: implicated_roots(state.signals)
        })

        state

      true ->
        state
    end
  end

  defp corroborated?(signals) do
    by_kind =
      signals
      |> Enum.reject(fn {kind, _i, _t} -> kind == :expectation_exceeded end)
      |> Enum.group_by(&elem(&1, 0), fn {_k, info, _t} -> signal_trees(info) end)
      |> Enum.map(fn {kind, trees} ->
        {kind, Enum.reduce(trees, MapSet.new(), &MapSet.union(&2, &1))}
      end)

    pairs = for {ka, ta} <- by_kind, {kb, tb} <- by_kind, ka < kb, do: {ta, tb}

    Enum.any?(pairs, fn {ta, tb} ->
      MapSet.size(ta) == 0 or MapSet.size(tb) == 0 or MapSet.size(MapSet.intersection(ta, tb)) > 0
    end)
  end

  defp signal_trees(info) when is_map(info) do
    (List.wrap(info[:root] || info["root"]) ++
       List.wrap(info[:roots] || info["roots"]) ++
       List.wrap(info[:scope] || info["scope"]))
    |> Enum.filter(&is_binary/1)
    |> MapSet.new()
  end

  defp signal_trees(_), do: MapSet.new()

  defp act(state, rule, ts) do
    roots = implicated_roots(state.signals)

    cond do
      state.hold != nil ->
        new_roots = Enum.reject(roots, &MapSet.member?(state.hold.roots, &1))

        if new_roots == [] do
          state
        else
          case safe_hold(state, "cascade_guard:#{rule}", new_roots) do
            :ok ->
              emit(state, "hold_extended", %{rule: rule, added_roots: new_roots})
              arm_ttl(state, new_roots, ts)

            {:error, _} ->
              state
          end
        end

      roots == [] ->
        emit(state, "intervention_skipped", %{rule: rule, reason: "no_implicated_roots"})
        state

      state.mode == :observe ->
        if past?(state.tripped_at, ts, signal_window_ms()) do
          emit(state, "would_intervene", %{
            rule: rule,
            roots: roots,
            signals: signal_summary(state)
          })

          Logger.warning(
            "[cascade_guard] would intervene (observe mode, rule=#{rule}, roots=#{inspect(roots)})"
          )

          %{state | tripped_at: ts}
        else
          state
        end

      true ->
        if past?(state.tripped_at, ts, retry_cooldown_ms()) do
          intervene(%{state | tripped_at: ts}, rule, roots, ts)
        else
          state
        end
    end
  end

  defp intervene(state, rule, roots, ts) do
    case prove_privilege(state, rule, roots) do
      :ok ->
        case safe_hold(state, "cascade_guard:#{rule}", roots) do
          :ok ->
            propose_escalation(state, rule, roots)
            safe_complete("cascade:intervene", %{}, "orchestrator:engine")
            armed = arm_ttl(state, roots, ts)
            ttl = (armed.hold && Map.get(armed.hold, :ttl_ms)) || hold_ttl_ms()

            emit(state, "cascade_intervention", %{
              rule: rule,
              roots: roots,
              ttl_ms: ttl,
              escalation: (armed.hold && Map.get(armed.hold, :escalation)) || 0,
              signals: signal_summary(state)
            })

            Logger.warning(
              "[cascade_guard] INTERVENED (rule=#{rule}): holding new spawns for roots " <>
                "#{inspect(roots)} — releasable via Crane.AuditGate.release_correlations/1, " <>
                "auto-releases in #{div(ttl, 60_000)} min"
            )

            armed

          {:error, reason} ->
            emit(state, "intervention_skipped", %{rule: rule, reason: inspect(reason)})
            state
        end

      {:error, reason} ->
        emit(state, "intervention_refused", %{rule: rule, roots: roots, reason: inspect(reason)})

        Logger.warning(
          "[cascade_guard] intervention refused — 'cascade:intervene' standing not granted " <>
            "(#{inspect(reason)}); observing only"
        )

        state
    end
  end

  defp arm_ttl(state, roots, ts) do
    new_roots =
      case state.hold do
        nil -> MapSet.new(roots)
        hold -> MapSet.union(hold.roots, MapSet.new(roots))
      end

    {escalation, ttl} = escalated_ttl(state, new_roots, ts)

    if state.hold && state.hold.timer, do: Process.cancel_timer(state.hold.timer)
    timer = Process.send_after(self(), :hold_ttl, ttl)

    if escalation > 0 and state.hold == nil do
      emit(state, "cascade_hold_escalated", %{
        roots: MapSet.to_list(new_roots),
        escalation: escalation,
        ttl_ms: ttl,
        released_ms_ago: ts - get_in(state, [:last_release, :at])
      })

      Logger.warning(
        "[cascade_guard] re-trip within #{div(retrip_window_ms(), 60_000)} min of release — hold TTL escalated ×#{escalation}: #{div(ttl, 60_000)} min"
      )
    end

    %{
      state
      | hold: %{
          roots: new_roots,
          since: (state.hold && state.hold.since) || ts,
          timer: timer,
          escalation: escalation,
          ttl_ms: ttl,
          recovered: (state.hold && Map.get(state.hold, :recovered)) || false
        }
    }
  end

  defp recover_hold(%{hold: hold} = state, _attempt) when hold != nil, do: state

  defp recover_hold(state, attempt) do
    case safe_gate_status(state) do
      %{cascade_active: true, cascade_roots: [_ | _] = roots} = gate ->
        by = Map.get(gate, :cascade_started_by)

        if own_hold?(by) do
          armed = arm_ttl(state, roots, now_ms())
          armed = %{armed | hold: Map.put(armed.hold, :recovered, true)}

          emit(state, "hold_recovered", %{
            roots: roots,
            started_by: by,
            held_count: Map.get(gate, :cascade_held_count),
            ttl_ms: armed.hold.ttl_ms
          })

          Logger.warning(
            "[cascade_guard] cascade hold on #{inspect(roots)} (#{inspect(by)}) survived a restart " <>
              "with no TTL — re-armed: auto-releases in #{div(armed.hold.ttl_ms, 60_000)} min"
          )

          armed
        else
          emit(state, "hold_recovery_declined", %{roots: roots, started_by: by})

          Logger.warning(
            "[cascade_guard] cascade hold on #{inspect(roots)} was armed by #{inspect(by)}, not this guard — " <>
              "left without a TTL, as it was before the restart; release via Crane.AuditGate.release_correlations/1"
          )

          state
        end

      %{cascade_active: _} ->
        state

      _unreadable when attempt < state.recover_attempts ->
        Process.send_after(self(), {:recover_hold, attempt + 1}, state.recover_retry_ms)
        state

      _unreadable ->
        emit(state, "hold_recovery_unreadable", %{attempts: attempt})

        Logger.error(
          "[cascade_guard] AuditGate unreadable after #{attempt} attempts — cannot tell whether a " <>
            "cascade hold survived the restart; if one did, it has no TTL (check AuditGate.status/0)"
        )

        state
    end
  end

  defp own_hold?("cascade_guard:" <> _), do: true
  defp own_hold?("unknown" <> _), do: true
  defp own_hold?(nil), do: true
  defp own_hold?(_), do: false

  defp escalated_ttl(state, roots, ts) do
    base = hold_ttl_ms()

    case {state.hold, Map.get(state, :last_release)} do
      {%{escalation: e}, _} when is_integer(e) ->
        {e, min(base * Integer.pow(2, e), hold_ttl_max_ms())}

      {nil, %{roots: prev, at: at, escalation: e}} ->
        if ts - at <= retrip_window_ms() and MapSet.size(MapSet.intersection(prev, roots)) > 0 do
          n = e + 1
          {n, min(base * Integer.pow(2, n), hold_ttl_max_ms())}
        else
          {0, base}
        end

      _ ->
        {0, base}
    end
  end

  defp retrip_window_ms, do: Application.get_env(:crane, :cascade_retrip_window_ms, 10 * 60_000)
  defp retry_cooldown_ms, do: Application.get_env(:crane, :cascade_retry_cooldown_ms, 60_000)
  defp hold_ttl_max_ms, do: Application.get_env(:crane, :cascade_hold_ttl_max_ms, 4 * 60 * 60_000)

  defp prove_privilege(state, rule, roots) do
    case state.require_fn.("cascade:intervene", %{}, "orchestrator:engine",
           context: %{rule: rule, roots: roots}
         ) do
      {:ok, _admission} -> :ok
      {:error, _} = err -> err
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp safe_complete(action, instance, principal) do
    Crane.Mandate.Gate.complete(action, instance, principal)
  rescue
    e ->
      Crane.FailSoft.record("cascade_guard.safe_complete", e)
      {:ok, []}
  catch
    :exit, reason ->
      Crane.FailSoft.record("cascade_guard.safe_complete", {:exit, reason})
      {:ok, []}
  end

  defp safe_hold(state, started_by, roots) do
    case state.hold_fn.(started_by, roots) do
      :ok -> :ok
      other -> {:error, other}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp safe_release(state, cleared_by) do
    state.release_fn.(cleared_by)
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp propose_escalation(state, rule, roots) do
    subject = %{
      trigger: "cascade_guard",
      rule: rule,
      roots: roots,
      signals: signal_summary(state),
      options: [
        "release: Crane.AuditGate.release_correlations(\"<you>\")",
        "the hold self-releases after #{div(hold_ttl_ms(), 60_000)} min",
        "disable: revoke privilege prv-orchestrator-cascade-intervene, or " <>
          "config :crane, :cascade_guard_mode, :observe"
      ]
    }

    try do
      case state.propose_fn.(:escalate_human, subject, "cascade_guard") do
        {:ok, decision} -> emit(state, "escalation_proposed", %{decision_id: decision.id})
        other -> emit(state, "escalation_proposed", %{fallback: true, result: inspect(other)})
      end
    rescue
      e ->
        Logger.warning(
          "[cascade_guard] ledger unreachable, EventLog fallback: #{Exception.message(e)}"
        )

        emit(state, "escalation_proposed", %{subject: safe_info(subject), fallback: true})
    catch
      :exit, reason ->
        Logger.warning(
          "[cascade_guard] ledger unreachable (exit #{inspect(reason)}), EventLog fallback"
        )

        emit(state, "escalation_proposed", %{subject: safe_info(subject), fallback: true})
    end
  end

  defp implicated_roots(signals) do
    signals
    |> Enum.flat_map(fn {_kind, info, _ts} ->
      List.wrap(info[:root] || info["root"]) ++ List.wrap(info[:roots] || info["roots"])
    end)
    |> Enum.filter(&is_binary/1)
    |> Enum.uniq()
  end

  defp signal_summary(state) do
    state.signals
    |> Enum.map(fn {kind, info, _ts} -> %{kind: kind, info: safe_info(info)} end)
    |> Enum.take(10)
  end

  defp safe_info(info) when is_map(info) do
    Map.new(info, fn {k, v} -> {k, safe_value(v)} end)
  end

  defp safe_info(info), do: inspect(info)

  defp safe_value(v) when is_binary(v) or is_number(v) or is_boolean(v) or is_atom(v), do: v
  defp safe_value(v) when is_list(v), do: Enum.map(Enum.take(v, 10), &safe_value/1)
  defp safe_value(v), do: inspect(v)

  defp interactive?(channel), do: EdgeExemption.interactive?(channel)

  defp emit(%{emitter: emitter}, type, payload) when is_function(emitter, 3) do
    emitter.(@stream, type, payload)
    :ok
  rescue
    e ->
      Logger.warning("[cascade_guard] emit #{type} failed: #{Exception.message(e)}")
      :ok
  end

  defp hold_remaining_ms(%{timer: ref}) when is_reference(ref) do
    case Process.read_timer(ref) do
      ms when is_integer(ms) -> ms
      false -> nil
    end
  end

  defp hold_remaining_ms(_), do: nil

  defp safe_gate_status(state) do
    state.gate_status_fn.()
  rescue
    _ -> :unreadable
  catch
    :exit, _ -> :unreadable
  end

  defp signal_window_ms,
    do: Application.get_env(:crane, :cascade_signal_window_ms, @signal_window_ms)

  defp spawn_rate_per_min,
    do: Application.get_env(:crane, :cascade_spawn_rate_per_min, @spawn_rate_per_min)

  defp hold_ttl_ms, do: Application.get_env(:crane, :cascade_hold_ttl_ms, @hold_ttl_ms)
  defp past?(nil, _now, _interval_ms), do: true
  defp past?(last, now, interval_ms), do: now - last > interval_ms

  defp now_ms, do: System.monotonic_time(:millisecond)
end
