# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ResourceBudget do
  @moduledoc """
  Runs the per-job resource budget for step limits. It holds the current parameters and mode
  (observe, enforce, or off) in a GenServer. On each assign call it counts running jobs from
  the job queue to classify load as exclusive, shared, or contended, then derives a step
  ceiling from that tier and the caller's fallback. In enforce mode it returns the derived
  value. In observe mode it returns the fallback and only records what would have been
  assigned. Each allocation is appended to the event log under budget:allocation. If the
  server is unavailable or the call fails, assign returns the fallback with mode off.
  - assign/2 returns the step ceiling and tier for an actor
  - configure/1 merges exclusive_max_steps, contended_max_steps, and contended_at
  - set_mode/1 switches between :observe and :enforce
  - params/0 and status/0 report the current settings and last assignment
  """

  use GenServer

  use Crane.Introspectable,
    name: "resource_budget",
    summary: "per-job step/token/wallclock envelope currently in force",
    via: :status

  require Logger

  alias Crane.EventLog

  @default_params %{
    exclusive_max_steps: 200,
    contended_max_steps: 20,
    contended_at: 3
  }

  @assign_timeout_ms 5_000

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec assign(String.t(), pos_integer()) :: %{
          max_steps: pos_integer(),
          tier: :exclusive | :shared | :contended | :unknown,
          mode: :observe | :enforce | :off,
          derived: pos_integer() | nil,
          signals: map()
        }
  def assign(actor, fallback) when is_integer(fallback) and fallback > 0 do
    GenServer.call(__MODULE__, {:assign, actor, fallback}, @assign_timeout_ms)
  rescue
    _ -> fail_open(fallback)
  catch
    :exit, _ -> fail_open(fallback)
  end

  @spec signals() :: %{active_jobs: non_neg_integer()}
  def signals, do: observe()

  @doc false
  def tier(signals, params), do: diagnose(signals, params)

  @spec params() :: map()
  def params do
    GenServer.call(__MODULE__, :params, @assign_timeout_ms)
  rescue
    _ -> @default_params
  catch
    :exit, _ -> @default_params
  end

  def status, do: GenServer.call(__MODULE__, :status)

  def set_mode(mode) when mode in [:observe, :enforce] do
    GenServer.call(__MODULE__, {:set_mode, mode})
  end

  def configure(params) when is_map(params) do
    GenServer.call(__MODULE__, {:configure, params})
  end

  @impl true
  def init(_opts) do
    env = Application.get_env(:crane, :resource_budget, [])
    params = Map.merge(@default_params, Map.new(Keyword.delete(env, :mode)))
    mode = Keyword.get(env, :mode, :observe)
    {:ok, %{mode: mode, params: params, assignments: 0, last_assignment: nil}}
  end

  @impl true
  def handle_call({:assign, actor, fallback}, _from, state) do
    signals = observe()
    tier = diagnose(signals, state.params)
    derived = ceiling_for(tier, fallback, state.params)
    enforced = state.mode == :enforce
    assigned = if enforced, do: derived, else: fallback

    event = if enforced, do: "assigned", else: "would_assign"

    EventLog.append("budget:allocation", event, %{
      actor: actor,
      tier: tier,
      derived: derived,
      fallback: fallback,
      assigned: assigned,
      signals: signals
    })

    if derived != fallback do
      Logger.info(
        "[resource_budget] #{actor}: tier=#{tier} #{event}=#{derived} " <>
          "(fallback #{fallback}, signals #{inspect(signals)})"
      )
    end

    last = %{
      actor: actor,
      tier: tier,
      derived: derived,
      fallback: fallback,
      assigned: assigned,
      signals: signals,
      at: DateTime.to_iso8601(DateTime.utc_now())
    }

    reply = %{
      max_steps: assigned,
      tier: tier,
      mode: state.mode,
      derived: derived,
      signals: signals
    }

    {:reply, reply, %{state | assignments: state.assignments + 1, last_assignment: last}}
  end

  def handle_call(:status, _from, state) do
    reply = %{
      mode: state.mode,
      params: state.params,
      assignments: state.assignments,
      last_assignment: state.last_assignment,
      signals: observe()
    }

    {:reply, reply, state}
  end

  def handle_call(:params, _from, state), do: {:reply, state.params, state}

  def handle_call({:set_mode, mode}, _from, state) do
    Logger.warning("[resource_budget] mode → #{mode}")
    {:reply, :ok, %{state | mode: mode}}
  end

  def handle_call({:configure, params}, _from, state) do
    merged = Map.merge(state.params, Map.take(params, Map.keys(@default_params)))
    {:reply, {:ok, merged}, %{state | params: merged}}
  end

  defp observe do
    %{active_jobs: safe_active_jobs()}
  end

  defp safe_active_jobs do
    length(Crane.JobQueue.running())
  catch
    kind, reason ->
      Crane.FailSoft.record("resource_budget.active_jobs", {kind, reason})
      0
  end

  defp diagnose(%{active_jobs: jobs}, %{contended_at: contended_at}) do
    cond do
      jobs >= contended_at -> :contended
      jobs == 0 -> :exclusive
      true -> :shared
    end
  end

  defp ceiling_for(:exclusive, fallback, params), do: max(params.exclusive_max_steps, fallback)
  defp ceiling_for(:contended, fallback, params), do: min(params.contended_max_steps, fallback)
  defp ceiling_for(:shared, fallback, _params), do: fallback

  defp fail_open(fallback) do
    %{max_steps: fallback, tier: :unknown, mode: :off, derived: nil, signals: %{}}
  end
end
