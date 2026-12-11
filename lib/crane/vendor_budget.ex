# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.VendorBudget do
  @moduledoc """
  Circuit breaker for outbound LLM vendor calls. The process holds a call budget for a time
  window, which is armed, disarmed, or auto-armed from application config. check/1 admits or
  refuses each call, returning :ok or an error such as :disarmed, :exhausted, :expired, or
  :shed. It also tracks usage by call class, sheds a class when total usage reaches its
  envelope or the class exceeds its per-minute line, and records threshold crossings and burn
  rate. Budget events are appended to the event log, and a high burn rate at 80% is reported
  to the cascade guard.
  - arm/2 sets max_calls and window_ms and enables the breaker
  - disarm/0 turns the breaker off with a manual reason
  - check/1 is the per-call gate, taking a call class
  - maybe_autoarm/1 re-arms from config when eligible
  - status/0 returns calls remaining and used, time left, and shed classes
  """

  use GenServer

  use Crane.Introspectable,
    name: "vendor_budget",
    summary: "vendor LLM call breaker: armed?, calls remaining/used, window expiry",
    via: :status

  require Logger

  alias Crane.VendorBudget.CallClass

  defstruct enabled: false,
            expires_at: nil,
            calls_remaining: 0,
            calls_used: 0,
            disarm_reason: nil,
            max_calls: 0,
            window_ms: nil,
            armed_at: nil,
            crossed: [],
            last_skip: nil,
            class_counts: %{},
            rate: nil,
            shed_until: %{},
            shed_evented: [],
            runaway_evented: %{}

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, %__MODULE__{}, name: __MODULE__)
  end

  def arm(max_calls \\ 10, window_ms \\ 30 * 60 * 1000) do
    GenServer.call(__MODULE__, {:arm, max_calls, window_ms})
  end

  def disarm do
    GenServer.call(__MODULE__, :disarm)
  end

  @spec check(Crane.VendorBudget.CallClass.class()) ::
          :ok | {:error, :disarmed | :exhausted | :expired | :shed}
  def check(class \\ :planner) do
    GenServer.call(__MODULE__, {:check, Crane.VendorBudget.CallClass.normalize(class)})
  end

  def status do
    GenServer.call(__MODULE__, :status)
  end

  @spec maybe_autoarm(:session_start | :scheduled_session_start | :hourly_tick | :day_start) ::
          {:ok, :armed} | {:skip, atom()}
  def maybe_autoarm(trigger)
      when trigger in [:session_start, :scheduled_session_start, :hourly_tick, :day_start] do
    GenServer.call(__MODULE__, {:maybe_autoarm, trigger})
  catch
    :exit, _ -> {:skip, :unavailable}
  end

  @impl true
  def init(state) do
    schedule_autoarm_tick()

    case Application.get_env(:crane, :vendor_budget_autoarm) do
      [max_calls: max_calls, window_minutes: window_minutes] when is_integer(max_calls) ->
        window_ms = window_minutes * 60_000
        now = System.monotonic_time(:millisecond)

        armed = %__MODULE__{
          enabled: true,
          expires_at: now + window_ms,
          calls_remaining: max_calls,
          calls_used: 0,
          max_calls: max_calls,
          window_ms: window_ms,
          armed_at: now,
          rate: CallClass.new_rate()
        }

        Logger.warning(
          "[vendor_budget] AUTO-ARMED on boot (VENDOR_BUDGET_AUTOARM set): " <>
            "max_calls=#{max_calls}, window=#{window_minutes}min — " <>
            "`crane rpc \"Crane.VendorBudget.disarm()\"` to override"
        )

        emit("armed", %{
          max_calls: max_calls,
          window_minutes: window_minutes,
          source: "autoarm_boot"
        })

        {:ok, armed}

      _ ->
        Logger.info(
          "[vendor_budget] circuit breaker DISARMED — arm via Crane.VendorBudget.arm/2 before use"
        )

        {:ok, state}
    end
  end

  @impl true
  def handle_call({:arm, max_calls, window_ms}, _from, _state) do
    now = System.monotonic_time(:millisecond)

    new_state = %__MODULE__{
      enabled: true,
      expires_at: now + window_ms,
      calls_remaining: max_calls,
      calls_used: 0,
      disarm_reason: nil,
      max_calls: max_calls,
      window_ms: window_ms,
      armed_at: now,
      rate: CallClass.new_rate()
    }

    minutes = Float.round(window_ms / 60_000, 1)
    Logger.info("[vendor_budget] ARMED: max_calls=#{max_calls}, window=#{minutes}min")
    emit("armed", %{max_calls: max_calls, window_minutes: minutes, source: "manual"})
    {:reply, {:ok, new_state}, new_state}
  end

  def handle_call(:disarm, _from, state) do
    new_state = %__MODULE__{state | enabled: false, expires_at: nil, disarm_reason: :manual}
    Logger.info("[vendor_budget] DISARMED manually")
    emit("disarmed", %{reason: "manual", calls_used: state.calls_used})
    {:reply, :ok, new_state}
  end

  def handle_call({:maybe_autoarm, trigger}, _from, state) do
    autoarm_config = Application.get_env(:crane, :vendor_budget_autoarm)

    {effective_enabled, effective_reason} =
      effective_status(state, System.monotonic_time(:millisecond))

    cond do
      effective_enabled ->
        {:reply, {:skip, :already_armed}, %{state | last_skip: nil}}

      state.disarm_reason == :manual ->
        {:reply, {:skip, :manual_disarm}, emit_skip(state, :manual_disarm)}

      not match?([max_calls: mc, window_minutes: _] when is_integer(mc), autoarm_config) ->
        {:reply, {:skip, :no_autoarm_config}, emit_skip(state, :no_autoarm_config)}

      not Crane.Eligibility.eligible?(:vendor_budget_autoarm) ->
        {:reply, {:skip, :ineligible_window}, emit_skip(state, :ineligible_window)}

      true ->
        max_calls = Keyword.fetch!(autoarm_config, :max_calls)
        window_minutes = Keyword.fetch!(autoarm_config, :window_minutes)
        window_ms = window_minutes * 60_000
        now = System.monotonic_time(:millisecond)

        new_state = %__MODULE__{
          enabled: true,
          expires_at: now + window_ms,
          calls_remaining: max_calls,
          calls_used: 0,
          disarm_reason: nil,
          max_calls: max_calls,
          window_ms: window_ms,
          armed_at: now,
          rate: CallClass.new_rate()
        }

        Logger.info(
          "[vendor_budget] AUTO-REARMED (trigger=#{trigger}): " <>
            "max_calls=#{max_calls}, window=#{window_minutes}min"
        )

        Crane.EventLog.append("vendor_budget", "autoarm", %{
          trigger: trigger,
          max_calls: max_calls,
          window_minutes: window_minutes,
          prior_disarm_reason: effective_reason || state.disarm_reason
        })

        {:reply, {:ok, :armed}, new_state}
    end
  end

  def handle_call(:check, from, state), do: handle_call({:check, :planner}, from, state)

  def handle_call({:check, _class}, _from, %{enabled: false} = state) do
    {:reply, {:error, :disarmed}, state}
  end

  def handle_call({:check, _class}, _from, %{calls_remaining: 0} = state) do
    new_state = %{state | enabled: false, disarm_reason: :exhausted}
    Logger.warning("[vendor_budget] call budget EXHAUSTED — auto-disarmed")
    emit("exhausted", burn_facts(state, System.monotonic_time(:millisecond)))
    {:reply, {:error, :exhausted}, new_state}
  end

  def handle_call({:check, class}, from, state) do
    now = System.monotonic_time(:millisecond)

    cond do
      now > state.expires_at ->
        emit("expired", burn_facts(state, now))

        case rollover(now) do
          %__MODULE__{} = rearmed ->
            Logger.info(
              "[vendor_budget] time window EXPIRED — rolled over (autoarm configured and eligible)"
            )

            handle_call({:check, class}, from, rearmed)

          nil ->
            new_state = %{state | enabled: false, disarm_reason: :expired}
            Logger.warning("[vendor_budget] time window EXPIRED — auto-disarmed")
            {:reply, {:error, :expired}, new_state}
        end

      shed_reason(state, class, now) != nil ->
        {:reply, {:error, :shed}, note_shed(state, class, shed_reason(state, class, now), now)}

      true ->
        rate = CallClass.note(state.rate || CallClass.new_rate(), class, now)

        new_state = %{
          state
          | calls_remaining: state.calls_remaining - 1,
            calls_used: state.calls_used + 1,
            class_counts: Map.update(state.class_counts, class, 1, &(&1 + 1)),
            rate: rate
        }

        {:reply, :ok, new_state |> maybe_runaway(class, now) |> maybe_cross_threshold(now)}
    end
  end

  def handle_call(:status, _from, state) do
    now = System.monotonic_time(:millisecond)
    ms_left = if state.expires_at, do: max(0, state.expires_at - now), else: nil
    {effective_enabled, effective_reason} = effective_status(state, now)

    reply = %{
      enabled: effective_enabled,
      calls_remaining: state.calls_remaining,
      calls_used: state.calls_used,
      ms_remaining: ms_left,
      disarm_reason: effective_reason,
      max_calls: state.max_calls,
      crossed: Enum.sort(state.crossed),
      class_counts: Map.new(CallClass.classes(), &{&1, Map.get(state.class_counts, &1, 0)}),
      shed: shed_now(state, now),
      recent_rates: if(state.rate, do: CallClass.recent_rates(state.rate, now), else: %{})
    }

    {:reply, reply, state}
  end

  defp shed_reason(state, class, now) do
    cond do
      CallClass.shed_at_envelope?(class, state.calls_used, state.max_calls) ->
        {:envelope, CallClass.shed_pct(class)}

      is_integer(Map.get(state.shed_until, class)) and Map.get(state.shed_until, class) > now ->
        :runaway

      true ->
        nil
    end
  end

  defp shed_now(state, now) do
    CallClass.shed_order()
    |> Enum.map(&{&1, shed_reason(state, &1, now)})
    |> Enum.reject(fn {_c, r} -> is_nil(r) end)
    |> Map.new()
  end

  defp note_shed(state, class, reason, now) do
    key = {class, reason}

    if key in state.shed_evented do
      state
    else
      facts = burn_facts(state, now)

      emit(
        "class_shed",
        Map.merge(facts, %{
          class: class,
          reason:
            case reason do
              {:envelope, pct} -> "envelope_#{pct}pct"
              other -> to_string(other)
            end,
          shed_until_ms:
            case reason do
              :runaway -> max(Map.get(state.shed_until, class, now) - now, 0)
              _ -> nil
            end
        })
      )

      Logger.warning(
        "[vendor_budget] class #{class} shed (#{inspect(reason)}): " <>
          "#{facts.calls_used}/#{facts.max_calls} used, by class #{inspect(facts.class_counts)}"
      )

      %{state | shed_evented: [key | state.shed_evented]}
    end
  end

  defp maybe_runaway(state, class, now) do
    bucket = div(now, CallClass.bucket_ms())

    if CallClass.runaway?(state.rate, class, now) and
         Map.get(state.runaway_evented, class) != bucket do
      rates = CallClass.recent_rates(state.rate, now)
      sheds? = CallClass.runaway_sheds?(class)

      emit(
        "class_runaway",
        Map.merge(burn_facts(state, now), %{
          class: class,
          line_per_min: CallClass.line(class),
          last_minutes: Map.get(rates, class, []),
          sheds: sheds?,
          shed_ms: if(sheds?, do: CallClass.runaway_shed_ms(), else: nil)
        })
      )

      Logger.warning(
        "[vendor_budget] class #{class} RUNAWAY: #{inspect(Map.get(rates, class))}/min against a line of " <>
          "#{CallClass.line(class)} — #{if sheds?, do: "shed for #{div(CallClass.runaway_shed_ms(), 60_000)} min", else: "observed"}"
      )

      state = %{state | runaway_evented: Map.put(state.runaway_evented, class, bucket)}

      if sheds? do
        %{
          state
          | shed_until: Map.put(state.shed_until, class, now + CallClass.runaway_shed_ms()),
            shed_evented: List.delete(state.shed_evented, {class, :runaway})
        }
      else
        state
      end
    else
      state
    end
  end

  defp rollover(now) do
    with [max_calls: max_calls, window_minutes: window_minutes]
         when is_integer(max_calls) and is_integer(window_minutes) and window_minutes > 0 <-
           Application.get_env(:crane, :vendor_budget_autoarm),
         true <- Crane.Eligibility.eligible?(:vendor_budget_autoarm) do
      window_ms = window_minutes * 60_000

      Crane.EventLog.append("vendor_budget", "autoarm", %{
        trigger: "expired_rollover",
        max_calls: max_calls,
        window_minutes: window_minutes,
        prior_disarm_reason: :expired
      })

      %__MODULE__{
        enabled: true,
        expires_at: now + window_ms,
        calls_remaining: max_calls,
        calls_used: 0,
        disarm_reason: nil,
        max_calls: max_calls,
        window_ms: window_ms,
        armed_at: now,
        rate: CallClass.new_rate()
      }
    else
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp effective_status(%{enabled: false} = state, _now), do: {false, state.disarm_reason}
  defp effective_status(%{calls_remaining: 0}, _now), do: {false, :exhausted}

  defp effective_status(%{expires_at: expires_at}, now)
       when is_integer(expires_at) and now > expires_at,
       do: {false, :expired}

  defp effective_status(state, _now), do: {true, state.disarm_reason}
  @thresholds [50, 80]
  @velocity_multiple 3

  defp maybe_cross_threshold(%{max_calls: max} = state, now) when is_integer(max) and max > 0 do
    pct_used = state.calls_used * 100 / max

    Enum.reduce(@thresholds, state, fn pct, acc ->
      if pct_used >= pct and pct not in acc.crossed do
        facts = burn_facts(acc, now)
        emit("threshold_crossed", Map.put(facts, :pct, pct))

        Logger.warning(
          "[vendor_budget] #{pct}% of call budget used (#{acc.calls_used}/#{max}, " <>
            "burn #{facts.burn_rate_per_min}/min vs nominal #{facts.nominal_per_min}/min)"
        )

        if pct == 80 and facts.burn_rate_per_min > @velocity_multiple * facts.nominal_per_min do
          signal_velocity(facts)
        end

        %{acc | crossed: [pct | acc.crossed]}
      else
        acc
      end
    end)
  end

  defp maybe_cross_threshold(state, _now), do: state

  defp burn_facts(state, now) do
    minutes = if state.armed_at, do: max((now - state.armed_at) / 60_000, 0.5), else: nil
    window_minutes = state.window_ms && state.window_ms / 60_000

    nominal =
      if is_integer(state.max_calls) and state.max_calls > 0 and window_minutes,
        do: Float.round(state.max_calls / window_minutes, 2),
        else: 0.0

    %{
      calls_used: state.calls_used,
      max_calls: state.max_calls,
      window_minutes: window_minutes,
      minutes_elapsed: minutes && Float.round(minutes, 2),
      burn_rate_per_min: (minutes && Float.round(state.calls_used / minutes, 2)) || 0.0,
      nominal_per_min: nominal,
      class_counts: Map.new(CallClass.classes(), &{&1, Map.get(state.class_counts || %{}, &1, 0)})
    }
  end

  defp signal_velocity(facts) do
    Crane.Governance.CascadeGuard.note_signal(:budget_velocity, facts)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp emit_skip(%{last_skip: reason} = state, reason), do: state

  defp emit_skip(state, reason) do
    emit("autoarm_skipped", %{
      reason: reason,
      prior_disarm_reason: state.disarm_reason,
      calls_used: state.calls_used
    })

    %{state | last_skip: reason}
  end

  defp emit(type, payload) do
    Crane.EventLog.append("vendor_budget", type, payload)
    :ok
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @impl true
  def handle_info(:autoarm_tick, state) do
    schedule_autoarm_tick()

    {:reply, _result, new_state} = handle_call({:maybe_autoarm, :hourly_tick}, nil, state)
    {:noreply, new_state}
  end

  defp schedule_autoarm_tick do
    now = DateTime.utc_now()
    seconds_into_hour = now.minute * 60 + now.second
    Process.send_after(self(), :autoarm_tick, (3600 - seconds_into_hour + 5) * 1000)
  end
end
