# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.StepBudget do
  @moduledoc """
  Tracks a per-job step budget for the orchestration loop. Each job is registered with a
  maximum number of steps (default 20), and each increment counts one step. When the count
  reaches the maximum, the job is marked halted and the caller receives a budget_exceeded
  halt. The process keeps the budget table in memory, keyed by job id, and records exhaustion
  and completion as events in the event log under the job and budget streams.
  - register/2 adds a job with a step limit and rejects duplicate registrations.
  - increment/1 counts a step, or returns a halt when the budget is spent.
  - extend/2 raises a job's limit by a positive integer.
  - status/1 and all/0 read budget entries; done/1 emits a done event and removes the job.
  """

  use GenServer
  require Logger

  alias Crane.EventLog

  @default_max 20

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, %{}, name: __MODULE__)
  end

  def register(job_id, max_steps \\ @default_max) do
    GenServer.call(__MODULE__, {:register, job_id, max_steps})
  end

  def increment(job_id) do
    GenServer.call(__MODULE__, {:increment, job_id})
  end

  def status(job_id) do
    GenServer.call(__MODULE__, {:status, job_id})
  end

  def done(job_id) do
    GenServer.cast(__MODULE__, {:done, job_id})
  end

  def extend(job_id, extra) when is_integer(extra) and extra > 0 do
    GenServer.call(__MODULE__, {:extend, job_id, extra})
  end

  def extend(_job_id, _extra), do: :ok

  def all do
    GenServer.call(__MODULE__, :all)
  end

  @impl true
  def init(state), do: {:ok, state}

  @impl true
  def handle_call({:register, job_id, max_steps}, _from, state) do
    if Map.has_key?(state, job_id) do
      {:reply, {:error, :already_registered}, state}
    else
      {:reply, :ok, Map.put(state, job_id, %{used: 0, max: max_steps})}
    end
  end

  def handle_call({:increment, job_id}, _from, state) do
    case Map.fetch(state, job_id) do
      {:ok, %{used: used, max: max}} ->
        new_used = used + 1

        if new_used >= max do
          Logger.warning("[budget] job #{job_id} exhausted (#{new_used}/#{max} steps)")
          EventLog.append("job:#{job_id}", "exceeded", %{steps: new_used, max: max})
          EventLog.append("budget:#{job_id}", "exceeded", %{steps: new_used, max: max})
          new_state = Map.put(state, job_id, %{used: new_used, max: max, halted: true})
          {:reply, {:halt, :budget_exceeded}, new_state}
        else
          Logger.debug("[budget] job #{job_id} step #{new_used}/#{max}")
          {:reply, :ok, Map.put(state, job_id, %{used: new_used, max: max})}
        end

      :error ->
        {:reply, {:error, :not_registered}, state}
    end
  end

  def handle_call({:status, job_id}, _from, state) do
    case Map.fetch(state, job_id) do
      {:ok, entry} -> {:reply, entry, state}
      :error -> {:reply, {:error, :not_registered}, state}
    end
  end

  def handle_call({:extend, job_id, extra}, _from, state) do
    case Map.fetch(state, job_id) do
      {:ok, %{max: max} = entry} ->
        {:reply, :ok, Map.put(state, job_id, %{entry | max: max + extra})}

      :error ->
        {:reply, {:error, :not_registered}, state}
    end
  end

  def handle_call(:all, _from, state), do: {:reply, state, state}

  @impl true
  def handle_cast({:done, job_id}, state) do
    EventLog.append("budget:#{job_id}", "done", Map.get(state, job_id, %{}))
    {:noreply, Map.delete(state, job_id)}
  end
end
