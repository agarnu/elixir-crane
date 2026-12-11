# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ReflexionBridge.Scheduler do
  @moduledoc """
  Runs the reflexion bridge scan on a recurring timer inside a GenServer. Scheduled runs are
  skipped while the bridge mode is off, and the time of the last run is recovered from the
  bridge's event stream so the interval carries across restarts. Scan failures and exits are
  logged and recorded as a failed-scan event instead of stopping the process. The module also
  provides an on-demand trigger and a query for the last run time.
  - start_link/1 starts the scheduler under its module name.
  - run_now/0 runs a scan immediately and returns its result.
  - last_run_at/0 returns the time of the most recent run.
  - The :interval_hours option, or the :reflexion_bridge_interval_hours app setting, sets the
    interval (default 168 hours).
  - When no prior run is recorded, the first scheduled run is delayed by 30 minutes.
  """

  use GenServer
  require Logger

  alias Crane.EventLog
  alias Crane.Improvement.ReflexionBridge

  @first_run_delay_ms :timer.minutes(30)

  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  def run_now, do: GenServer.call(__MODULE__, :run_now, :timer.minutes(5))

  def last_run_at, do: GenServer.call(__MODULE__, :last_run_at)

  @impl true
  def init(opts) do
    hours =
      Keyword.get(
        opts,
        :interval_hours,
        Application.get_env(:crane, :reflexion_bridge_interval_hours, 168)
      )

    state = %{last_run_at: replay_last_run(), interval_ms: hours * 3_600_000}
    if ReflexionBridge.mode() != :off, do: schedule(state)

    Logger.info(
      "[reflexion_bridge] scheduler started (mode #{ReflexionBridge.mode()}), last scan: #{inspect(state.last_run_at)}"
    )

    {:ok, state}
  end

  @impl true
  def handle_info(:run, state) do
    if ReflexionBridge.mode() == :off do
      {:noreply, state}
    else
      run()
      state = %{state | last_run_at: DateTime.utc_now()}
      schedule(state)
      {:noreply, state}
    end
  end

  @impl true
  def handle_call(:run_now, _from, state) do
    {:reply, run(), %{state | last_run_at: DateTime.utc_now()}}
  end

  def handle_call(:last_run_at, _from, state), do: {:reply, state.last_run_at, state}

  defp run do
    ReflexionBridge.scan()
  rescue
    e ->
      Logger.warning("[reflexion_bridge] scheduled scan crashed: #{Exception.message(e)}")

      try do
        EventLog.append(ReflexionBridge.stream(), "bridge_scan_failed", %{
          reason: Exception.message(e)
        })
      rescue
        _ -> :ok
      end

      {:error, {:exception, Exception.message(e)}}
  catch
    :exit, reason ->
      Logger.warning("[reflexion_bridge] scheduled scan exited: #{inspect(reason)}")
      {:error, {:exit, reason}}
  end

  defp replay_last_run do
    case EventLog.recent(ReflexionBridge.stream(), 1) do
      [%{at: %DateTime{} = at} | _] -> at
      _ -> nil
    end
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp schedule(%{last_run_at: nil}), do: Process.send_after(self(), :run, @first_run_delay_ms)

  defp schedule(%{last_run_at: last, interval_ms: interval}) do
    elapsed = DateTime.diff(DateTime.utc_now(), last, :millisecond)
    Process.send_after(self(), :run, max(interval - elapsed, :timer.minutes(1)))
  end
end
