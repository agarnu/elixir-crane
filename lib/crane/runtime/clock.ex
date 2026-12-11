# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Runtime.Clock do
  @moduledoc """
  Tracks the runtime clock: when the node booted, how long it has been up, how long this
  process has been active on the monotonic clock, and how much time was lost to suspension. On
  each periodic tick it compares OS wall time with monotonic time to detect suspension gaps
  and backward steps in the OS clock. Counters are kept in a persistent term so they survive a
  supervisor restart, and resume, step, and restart events are emitted to the runtime:clock
  stream.
  - status/1 returns the current clock snapshot, or a placeholder map with unavailable set if
    the server cannot be reached.
  - tick/1 runs an immediate gap check and returns the updated snapshot.
  - gap/3 computes unaccounted time between an OS measurement and a monotonic measurement, or
    reports a backward step.
  - boot_at/0 returns the recorded boot instant.
  - gap_threshold_ms/0 returns the suspension threshold, 120000 ms.
  """

  use GenServer

  use Crane.Introspectable,
    name: "runtime_clock",
    summary: "the runtime clock: real or simulated, and its current offset",
    via: :status

  require Logger

  @stream "runtime:clock"
  @tick_ms 30_000
  @gap_threshold_ms 120_000
  @backward_step_ms 60_000
  @boot_key {__MODULE__, :boot}

  @type status :: %{
          boot_at: DateTime.t(),
          uptime_ms: non_neg_integer(),
          active_ms: non_neg_integer(),
          suspended_ms: non_neg_integer(),
          resumes: non_neg_integer(),
          last_resumed_at: DateTime.t() | nil,
          last_gap_ms: non_neg_integer() | nil,
          supervisor_restarts: non_neg_integer()
        }

  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec boot_at() :: DateTime.t()
  def boot_at do
    case :persistent_term.get(@boot_key, nil) do
      %{boot_at: %DateTime{} = at} ->
        at

      _ ->
        {uptime_ms, _} = :erlang.statistics(:wall_clock)
        DateTime.add(DateTime.utc_now(), -uptime_ms, :millisecond)
    end
  end

  @spec status(GenServer.server()) :: map()
  def status(server \\ __MODULE__) do
    GenServer.call(server, :status)
  catch
    :exit, _ -> %{boot_at: boot_at(), unavailable: true}
  end

  @spec tick(GenServer.server()) :: status()
  def tick(server \\ __MODULE__), do: GenServer.call(server, :tick)

  @spec gap(integer(), integer(), non_neg_integer()) ::
          non_neg_integer() | {:stepped_back, pos_integer()}
  def gap(os_elapsed_ms, mono_elapsed_ms, accounted_ms)
      when is_integer(os_elapsed_ms) and is_integer(mono_elapsed_ms) and is_integer(accounted_ms) do
    case os_elapsed_ms - mono_elapsed_ms - accounted_ms do
      d when d >= 0 -> d
      d when -d >= @backward_step_ms -> {:stepped_back, -d}
      _ -> 0
    end
  end

  def gap_threshold_ms, do: @gap_threshold_ms

  def stream, do: @stream

  @impl true
  def init(opts) do
    os_fn = Keyword.get(opts, :os_fn, fn -> System.os_time(:millisecond) end)
    mono_fn = Keyword.get(opts, :mono_fn, fn -> System.monotonic_time(:millisecond) end)
    now_fn = Keyword.get(opts, :now_fn, &DateTime.utc_now/0)
    emit_fn = Keyword.get(opts, :emit_fn, &Crane.EventLog.append/3)
    tick_ms = Keyword.get(opts, :tick_ms, @tick_ms)
    key = persist_key(opts)

    base = %{
      os_fn: os_fn,
      mono_fn: mono_fn,
      now_fn: now_fn,
      emit_fn: emit_fn,
      tick_ms: tick_ms,
      persist_key: key,
      steps_back: 0
    }

    {state, restored?} =
      case key && :persistent_term.get(key, nil) do
        %{boot_at: %DateTime{}} = rec ->
          {Map.merge(base, restore_from(rec, os_fn, mono_fn)), true}

        _ ->
          {Map.merge(base, %{
             boot_at: now_fn.(),
             boot_os: os_fn.(),
             boot_mono: mono_fn.(),
             suspended_ms: 0,
             resumes: 0,
             last_resumed_at: nil,
             last_gap_ms: nil,
             supervisor_restarts: 0
           }), false}
      end

    persist(state)
    schedule(state)

    if restored? do
      {:ok, state, {:continue, :announce_restart}}
    else
      {:ok, state}
    end
  end

  defp restore_from(rec, os_fn, mono_fn) do
    %{
      boot_at: rec.boot_at,
      boot_os: Map.get(rec, :boot_os) || os_fn.(),
      boot_mono: Map.get(rec, :boot_mono) || mono_fn.(),
      suspended_ms: Map.get(rec, :suspended_ms, 0),
      resumes: Map.get(rec, :resumes, 0),
      last_resumed_at: Map.get(rec, :last_resumed_at),
      last_gap_ms: Map.get(rec, :last_gap_ms),
      supervisor_restarts: Map.get(rec, :supervisor_restarts, 0) + 1
    }
  end

  defp persist_key(opts) do
    case Keyword.fetch(opts, :persist_key) do
      {:ok, key} -> key
      :error -> if Keyword.get(opts, :name, __MODULE__) == __MODULE__, do: @boot_key
    end
  end

  defp persist(%{persist_key: nil}), do: :ok

  defp persist(state) do
    :persistent_term.put(state.persist_key, %{
      boot_at: state.boot_at,
      boot_os: state.boot_os,
      boot_mono: state.boot_mono,
      suspended_ms: state.suspended_ms,
      resumes: state.resumes,
      last_resumed_at: state.last_resumed_at,
      last_gap_ms: state.last_gap_ms,
      supervisor_restarts: state.supervisor_restarts
    })

    :ok
  end

  @impl true
  def handle_continue(:announce_restart, state) do
    Logger.warning(
      "[runtime] clock restarted by its supervisor without the node rebooting — " <>
        "restart ##{state.supervisor_restarts}. Boot instant #{DateTime.to_iso8601(state.boot_at)} " <>
        "and #{format_ms(state.suspended_ms)} of recorded suspension across #{state.resumes} " <>
        "resume(s) were preserved; boot_at is NOT the time of this restart."
    )

    safe_emit(state, "supervisor_restarted", %{
      supervisor_restarts: state.supervisor_restarts,
      boot_at: DateTime.to_iso8601(state.boot_at),
      suspended_ms: state.suspended_ms,
      resumes: state.resumes,
      observed_at: DateTime.to_iso8601(state.now_fn.())
    })

    {:noreply, state}
  end

  @impl true
  def handle_call(:status, _from, state), do: {:reply, build_status(state), state}

  def handle_call(:tick, _from, state) do
    state = check(state)
    {:reply, build_status(state), state}
  end

  @impl true
  def handle_info(:tick, state) do
    state = check(state)
    schedule(state)
    {:noreply, state}
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp schedule(%{tick_ms: :manual}), do: :ok

  defp schedule(%{tick_ms: ms}) when is_integer(ms) and ms > 0,
    do: Process.send_after(self(), :tick, ms)

  defp check(state) do
    os_elapsed = state.os_fn.() - state.boot_os
    mono_elapsed = state.mono_fn.() - state.boot_mono

    case gap(os_elapsed, mono_elapsed, state.suspended_ms) do
      d when is_integer(d) and d >= @gap_threshold_ms ->
        resumed_at = state.now_fn.()
        suspended_ms = state.suspended_ms + d

        Logger.warning(
          "[runtime] clock resumed after #{format_ms(d)} of suspension (host sleep or container " <>
            "pause) — boot #{DateTime.to_iso8601(state.boot_at)}, uptime #{format_ms(os_elapsed)}, " <>
            "process active #{format_ms(mono_elapsed)}, suspended #{format_ms(suspended_ms)} total " <>
            "across #{state.resumes + 1} resume(s). Timers on the monotonic clock did not see this gap."
        )

        safe_emit(state, "runtime_resumed", %{
          gap_ms: d,
          resumed_at: DateTime.to_iso8601(resumed_at),
          boot_at: DateTime.to_iso8601(state.boot_at),
          uptime_ms: os_elapsed,
          active_ms: mono_elapsed,
          suspended_ms_total: suspended_ms,
          resumes: state.resumes + 1
        })

        %{
          state
          | suspended_ms: suspended_ms,
            resumes: state.resumes + 1,
            last_resumed_at: resumed_at,
            last_gap_ms: d
        }
        |> tap(&persist/1)

      {:stepped_back, ms} ->
        Logger.warning(
          "[runtime] OS clock stepped back by #{format_ms(ms)} — clock adjustment, not a suspension"
        )

        safe_emit(state, "clock_stepped", %{
          step_ms: -ms,
          observed_at: DateTime.to_iso8601(state.now_fn.())
        })

        %{state | suspended_ms: state.suspended_ms - ms, steps_back: state.steps_back + 1}
        |> tap(&persist/1)

      _ ->
        state
    end
  end

  defp build_status(state) do
    os_elapsed = max(state.os_fn.() - state.boot_os, 0)
    mono_elapsed = max(state.mono_fn.() - state.boot_mono, 0)

    %{
      boot_at: state.boot_at,
      uptime_ms: os_elapsed,
      active_ms: mono_elapsed,
      suspended_ms: max(state.suspended_ms, 0),
      resumes: state.resumes,
      last_resumed_at: state.last_resumed_at,
      last_gap_ms: state.last_gap_ms,
      supervisor_restarts: state.supervisor_restarts
    }
  end

  defp safe_emit(state, type, payload) do
    state.emit_fn.(@stream, type, payload)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  @doc false
  def format_ms(ms) when is_integer(ms) do
    total_s = div(max(ms, 0), 1000)
    d = div(total_s, 86_400)
    h = div(rem(total_s, 86_400), 3600)
    m = div(rem(total_s, 3600), 60)

    cond do
      d > 0 -> "#{d}d #{h}h #{m}m"
      h > 0 -> "#{h}h #{m}m"
      true -> "#{m}m"
    end
  end
end
