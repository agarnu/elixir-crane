# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.PlanStore do
  @moduledoc """
  Persists and restores orchestrator plan state on top of the event log. Each plan is appended
  as a snapshot to the orchestrator plans stream, and replay rebuilds the active plans from
  the first snapshot per initiative that the reader returns. Change detection compares a hash
  fingerprint of each plan against previously recorded digests. The module also maps
  dispatched sub-goals to their job ids and reads each job's stream to classify its outcome.
  Read failures are recorded through the fail-soft recorder and yield empty results or :lost
  rather than raising.
  - snapshot/1 appends a plan_snapshot event and returns the plan's fingerprint.
  - changed/2 returns the plans whose fingerprint differs from the given digests, along with
    the updated digests.
  - replay/1 rebuilds the active plans from the snapshot stream.
  - job_index/1 maps dispatched sub-goal job ids to {initiative_id, sub_goal_id}.
  - job_outcome/2 classifies a job as success, failure, or lost from its terminal event.
  """

  alias Crane.EventLog
  alias Crane.Orchestrator.Plan

  @stream "orchestrator:plans"
  @replay_limit 300
  @job_terminal_limit 20

  def stream, do: @stream

  @spec snapshot(Plan.t()) :: term()
  def snapshot(%Plan{} = plan) do
    map = Plan.to_map(plan)

    EventLog.append(@stream, "plan_snapshot", %{
      initiative_id: plan.initiative_id,
      plan_id: plan.id,
      status: Atom.to_string(plan.status),
      plan: map,
      at: DateTime.to_iso8601(DateTime.utc_now())
    })

    fingerprint(map)
  end

  @spec changed(%{String.t() => Plan.t()}, map()) :: {[Plan.t()], map()}
  def changed(plans, fingerprints) when is_map(plans) and is_map(fingerprints) do
    Enum.reduce(plans, {[], %{}}, fn {initiative_id, plan}, {due, digests} ->
      digest = fingerprint(Plan.to_map(plan))

      if Map.get(fingerprints, initiative_id) == digest,
        do: {due, Map.put(digests, initiative_id, digest)},
        else: {[plan | due], Map.put(digests, initiative_id, digest)}
    end)
  end

  @doc false
  def fingerprint(map) when is_map(map) do
    :erlang.phash2(map)
  end

  @spec replay((String.t(), pos_integer() -> [map()])) :: %{String.t() => Plan.t()}
  def replay(reader) when is_function(reader, 2) do
    reader.(@stream, @replay_limit)
    |> Enum.filter(&(Map.get(&1, :type) == "plan_snapshot"))
    |> Enum.reduce(%{}, fn event, acc ->
      payload = stringify(Map.get(event, :payload) || %{})
      id = payload["initiative_id"]

      if is_binary(id) and not Map.has_key?(acc, id),
        do: Map.put(acc, id, payload["plan"]),
        else: acc
    end)
    |> Enum.flat_map(fn {id, map} ->
      case is_map(map) && safe_from_map(stringify(map)) do
        %Plan{status: :active} = plan -> [{id, plan}]
        _ -> []
      end
    end)
    |> Map.new()
  rescue
    e ->
      Crane.FailSoft.record("plan_store.replay", e)
      %{}
  catch
    :exit, reason ->
      Crane.FailSoft.record("plan_store.replay", %RuntimeError{
        message: "reader exited: #{inspect(reason)}"
      })

      %{}
  end

  defp safe_from_map(map) do
    Plan.from_map(map)
  rescue
    e ->
      Crane.FailSoft.record("plan_store.safe_from_map", e)
      nil
  end

  @spec job_index(%{String.t() => Plan.t()}) :: %{String.t() => {String.t(), String.t()}}
  def job_index(plans) do
    for {initiative_id, %Plan{sub_goals: sgs}} <- plans,
        {sg_id, sg} <- sgs,
        sg.status == :dispatched and is_binary(sg.job_id),
        into: %{},
        do: {sg.job_id, {initiative_id, sg_id}}
  end

  @spec job_outcome(String.t(), (String.t(), pos_integer() -> [map()])) ::
          {:success, map()} | {:failure, map()} | :lost
  def job_outcome(job_id, reader) when is_binary(job_id) and is_function(reader, 2) do
    reader.("job:#{job_id}", @job_terminal_limit)
    |> Enum.map(&{Map.get(&1, :type), stringify(Map.get(&1, :payload) || %{})})
    |> Enum.find(fn {type, _} -> type in ["done", "error", "killed"] end)
    |> case do
      {"done", p} ->
        status = p["done_status"]
        result = %{result: p["result"], steps: p["steps"], restored: true}

        if (is_binary(status) and not Crane.Jobs.DoneStatus.claims_completion?(status)) or
             p["halted"] == true do
          {:failure,
           Map.put(
             result,
             :error,
             "actor reported #{status || "halted"}: #{inspect(p["result"])}"
           )}
        else
          {:success, result}
        end

      {"error", p} ->
        {:failure, %{error: "job error: #{p["reason"]}", restored: true}}

      {"killed", p} ->
        {:failure, %{error: "job killed: #{p["reason"]}", restored: true}}

      nil ->
        :lost
    end
  rescue
    e ->
      Crane.FailSoft.record("plan_store.job_outcome", e)
      :lost
  catch
    :exit, reason ->
      Crane.FailSoft.record("plan_store.job_outcome", %RuntimeError{
        message: "reader exited: #{inspect(reason)}"
      })

      :lost
  end

  def lost_result(job_id),
    do: %{
      error: "job #{job_id} lost at node restart (no terminal row on its stream)",
      restored: true
    }

  defp stringify(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {to_string(k), stringify(v)} end)
  end

  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(other), do: other
end
