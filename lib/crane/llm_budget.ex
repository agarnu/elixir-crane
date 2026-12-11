# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LlmBudget do
  @moduledoc """
  Circuit breaker that meters calls to the local LLM, held as a GenServer. It tracks the armed
  state, remaining and used call counts, an expiry time, and the last disarm reason, and it
  auto-disarms when the budget runs out or the window lapses. A relaxed mode turns count
  enforcement off, and automatic re-arming is gated by an eligibility check and logged to the
  event log. Enforcement and auto-arm settings come from the application environment.
  - arm/2 sets the call budget and window in milliseconds (defaults: 1000 calls, 120 minutes).
  - check/0 consumes one call and returns :ok, or an error for disarmed, exhausted, or
    expired.
  - status/0 reports enabled state, enforcement, remaining and used counts, time left, and
    disarm reason.
  - maybe_autoarm/1 re-arms from configuration when eligible and not manually disarmed.
  """

  use GenServer

  use Crane.Introspectable,
    name: "llm_budget",
    summary: "local llamacpp call breaker: armed?, calls remaining/used, window expiry",
    via: :status

  require Logger

  defstruct enabled: false,
            expires_at: nil,
            calls_remaining: 0,
            calls_used: 0,
            disarm_reason: nil,
            enforcing: true

  def start_link(_opts \\ []) do
    GenServer.start_link(__MODULE__, %__MODULE__{}, name: __MODULE__)
  end

  @spec arm(pos_integer(), pos_integer()) :: {:ok, %__MODULE__{}}
  def arm(max_calls \\ 1000, window_ms \\ 120 * 60 * 1000)

  def arm(max_calls, window_ms) when is_integer(max_calls) and is_integer(window_ms) do
    GenServer.call(__MODULE__, {:arm, max_calls, window_ms})
  end

  def arm(max_calls, window_ms) do
    raise ArgumentError,
          "Crane.LlmBudget.arm/2 takes positional integers (max_calls, window_ms) — " <>
            "there is no map form. Got: arm(#{inspect(max_calls)}, #{inspect(window_ms)}). " <>
            "Use e.g. Crane.LlmBudget.arm(1000, 7_200_000)."
  end

  def disarm do
    GenServer.call(__MODULE__, :disarm)
  end

  @spec relax() :: :ok
  def relax do
    GenServer.call(__MODULE__, :relax)
  end

  @spec calls_permitted?() :: boolean()
  def calls_permitted? do
    case status() do
      %{enforcing: false} -> true
      %{enabled: enabled} -> enabled
      _ -> false
    end
  catch
    _, _ -> false
  end

  @spec check() :: :ok | {:error, :disarmed | :exhausted | :expired}
  def check do
    GenServer.call(__MODULE__, :check)
  end

  def status do
    GenServer.call(__MODULE__, :status)
  end

  @spec maybe_autoarm(:session_start | :scheduled_session_start | :day_start) ::
          {:ok, :armed} | {:skip, atom()}
  def maybe_autoarm(trigger)
      when trigger in [:session_start, :scheduled_session_start, :day_start] do
    GenServer.call(__MODULE__, {:maybe_autoarm, trigger})
  catch
    :exit, _ -> {:skip, :unavailable}
  end

  @impl true
  def init(state) do
    schedule_autoarm_tick()
    enforcing = Application.get_env(:crane, :llm_budget_enforce, true)
    state = %{state | enforcing: enforcing}

    cond do
      not enforcing ->
        Logger.info(
          "[llm_budget] call-count enforcement OFF (:llm_budget_enforce false) — " <>
            "local LLM calls are unmetered. Re-enter enforcement with Crane.LlmBudget.arm/2 " <>
            "(budget) or disarm/0 (hard stop)."
        )

        {:ok, state}

      match?(
        [max_calls: mc, window_minutes: _] when is_integer(mc),
        Application.get_env(:crane, :llm_budget_autoarm)
      ) ->
        [max_calls: max_calls, window_minutes: window_minutes] =
          Application.get_env(:crane, :llm_budget_autoarm)

        window_ms = window_minutes * 60_000

        armed = %{
          state
          | enabled: true,
            expires_at: System.monotonic_time(:millisecond) + window_ms,
            calls_remaining: max_calls,
            calls_used: 0
        }

        Logger.warning(
          "[llm_budget] AUTO-ARMED on boot (LLM_BUDGET_AUTOARM set): " <>
            "max_calls=#{max_calls}, window=#{window_minutes}min — " <>
            "POST /llm/disarm (or `crane rpc \"Crane.LlmBudget.disarm()\"`) to override"
        )

        {:ok, armed}

      true ->
        Logger.info("[llm_budget] circuit breaker DISARMED — arm via POST /llm/arm before use")
        {:ok, state}
    end
  end

  @impl true
  def handle_call({:arm, max_calls, window_ms}, _from, _state) do
    expires_at = System.monotonic_time(:millisecond) + window_ms

    new_state = %__MODULE__{
      enabled: true,
      expires_at: expires_at,
      calls_remaining: max_calls,
      calls_used: 0,
      disarm_reason: nil,
      enforcing: true
    }

    minutes = Float.round(window_ms / 60_000, 1)
    Logger.info("[llm_budget] ARMED: max_calls=#{max_calls}, window=#{minutes}min (enforcing)")
    {:reply, {:ok, new_state}, new_state}
  end

  def handle_call(:disarm, _from, state) do
    new_state = %__MODULE__{
      state
      | enabled: false,
        expires_at: nil,
        disarm_reason: :manual,
        enforcing: true
    }

    Logger.info("[llm_budget] DISARMED manually (enforcing)")
    {:reply, :ok, new_state}
  end

  def handle_call(:relax, _from, state) do
    new_state = %__MODULE__{state | enforcing: false, disarm_reason: nil}

    Logger.warning("[llm_budget] call-count enforcement OFF — local LLM calls unmetered")

    {:reply, :ok, new_state}
  end

  def handle_call({:maybe_autoarm, trigger}, _from, state) do
    autoarm_config = Application.get_env(:crane, :llm_budget_autoarm)

    {effective_enabled, _effective_reason} =
      effective_status(state, System.monotonic_time(:millisecond))

    cond do
      not state.enforcing ->
        {:reply, {:skip, :not_enforcing}, state}

      effective_enabled ->
        {:reply, {:skip, :already_armed}, state}

      state.disarm_reason == :manual ->
        {:reply, {:skip, :manual_disarm}, state}

      not match?([max_calls: mc, window_minutes: _] when is_integer(mc), autoarm_config) ->
        {:reply, {:skip, :no_autoarm_config}, state}

      not Crane.Eligibility.eligible?(:llm_budget_autoarm) ->
        {:reply, {:skip, :ineligible_window}, state}

      true ->
        max_calls = Keyword.fetch!(autoarm_config, :max_calls)
        window_minutes = Keyword.fetch!(autoarm_config, :window_minutes)
        window_ms = window_minutes * 60_000

        new_state = %__MODULE__{
          enabled: true,
          expires_at: System.monotonic_time(:millisecond) + window_ms,
          calls_remaining: max_calls,
          calls_used: 0,
          disarm_reason: nil
        }

        Logger.info(
          "[llm_budget] AUTO-REARMED (trigger=#{trigger}): " <>
            "max_calls=#{max_calls}, window=#{window_minutes}min"
        )

        Crane.EventLog.append("llm_budget", "autoarm", %{
          trigger: trigger,
          max_calls: max_calls,
          window_minutes: window_minutes,
          prior_disarm_reason: state.disarm_reason
        })

        {:reply, {:ok, :armed}, new_state}
    end
  end

  def handle_call(:check, _from, %{enforcing: false} = state) do
    {:reply, :ok, %{state | calls_used: state.calls_used + 1}}
  end

  def handle_call(:check, _from, %{enabled: false} = state) do
    {:reply, {:error, :disarmed}, state}
  end

  def handle_call(:check, _from, %{calls_remaining: 0} = state) do
    new_state = %{state | enabled: false, disarm_reason: :exhausted}
    Logger.warning("[llm_budget] call budget EXHAUSTED — auto-disarmed")
    {:reply, {:error, :exhausted}, new_state}
  end

  def handle_call(:check, _from, state) do
    now = System.monotonic_time(:millisecond)

    if now > state.expires_at do
      new_state = %{state | enabled: false, disarm_reason: :expired}
      Logger.warning("[llm_budget] time window EXPIRED — auto-disarmed")
      {:reply, {:error, :expired}, new_state}
    else
      new_state = %{
        state
        | calls_remaining: state.calls_remaining - 1,
          calls_used: state.calls_used + 1
      }

      {:reply, :ok, new_state}
    end
  end

  def handle_call(:status, _from, state) do
    now = System.monotonic_time(:millisecond)
    ms_left = if state.expires_at, do: max(0, state.expires_at - now), else: nil
    {effective_enabled, effective_reason} = effective_status(state, now)

    reply = %{
      enabled: effective_enabled,
      enforcing: state.enforcing,
      calls_remaining: state.calls_remaining,
      calls_used: state.calls_used,
      ms_remaining: ms_left,
      disarm_reason: effective_reason
    }

    {:reply, reply, state}
  end

  defp effective_status(%{enabled: false} = state, _now), do: {false, state.disarm_reason}
  defp effective_status(%{calls_remaining: 0}, _now), do: {false, :exhausted}

  defp effective_status(%{expires_at: expires_at}, now)
       when is_integer(expires_at) and now > expires_at,
       do: {false, :expired}

  defp effective_status(state, _now), do: {true, state.disarm_reason}

  @impl true
  def handle_info(:autoarm_tick, state) do
    schedule_autoarm_tick()

    now = DateTime.utc_now()
    hour_ago = DateTime.add(now, -3600, :second)
    eligible_now = Crane.Eligibility.weight_at(:llm_budget_autoarm, now) > 0
    eligible_before = Crane.Eligibility.weight_at(:llm_budget_autoarm, hour_ago) > 0

    if eligible_now and not eligible_before do
      {:reply, _result, new_state} = handle_call({:maybe_autoarm, :day_start}, nil, state)
      {:noreply, new_state}
    else
      {:noreply, state}
    end
  end

  defp schedule_autoarm_tick do
    now = DateTime.utc_now()
    seconds_into_hour = now.minute * 60 + now.second
    Process.send_after(self(), :autoarm_tick, (3600 - seconds_into_hour + 5) * 1000)
  end
end
