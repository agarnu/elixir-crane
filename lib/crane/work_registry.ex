# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.WorkRegistry do
  @moduledoc """
  This module is a process registry of in-flight jobs, backed by a duplicate-key Elixir
  Registry. It records each job that carries a non-empty capability, keyed by its lineage root
  and capability, so callers can find overlapping work. Lookups drop dead processes and
  exclude the requesting job and its ancestors. Registry and metadata failures are recorded
  through Crane.FailSoft and return empty results rather than raising. Goal text is truncated
  to 400 characters.
  - register/2 adds a job when its payload has a capability, otherwise it returns :skipped.
  - in_flight/3 lists live jobs for a root and capability, excluding the requester and its
    ancestors, sorted by start time.
  - all/0 lists every live registered job.
  - lineage_of/1 returns a job's ancestor chain from the registry, or walks parent metadata up
    to 16 hops when the job is not registered.
  """

  require Logger

  @name __MODULE__

  @type entry :: %{
          job_id: String.t(),
          pid: pid(),
          capability: String.t(),
          root: String.t(),
          actor_id: String.t() | nil,
          goal: String.t() | nil,
          tags: [String.t()],
          lineage: [String.t()],
          since_ms: integer()
        }

  def child_spec(_opts) do
    Registry.child_spec(keys: :duplicate, name: @name)
  end

  @spec register(String.t(), map()) :: :ok | :skipped
  def register(job_id, payload) when is_binary(job_id) and is_map(payload) do
    case capability_of(payload) do
      nil ->
        :skipped

      capability ->
        root = Crane.Jobs.LineageEffects.root_for(payload, job_id)
        parent = get(payload, :parent_job)

        value = %{
          job_id: job_id,
          capability: capability,
          root: root,
          actor_id: get(payload, :delegate_actor),
          goal: goal_of(payload),
          tags: Crane.WorkIdentity.tag_set(get(payload, :work_tags)) |> MapSet.to_list(),
          lineage: [job_id | lineage_of(parent)],
          since_ms: System.monotonic_time(:millisecond)
        }

        case Registry.register(@name, {root, capability}, value) do
          {:ok, _} ->
            :ok

          {:error, reason} ->
            Logger.debug("[work_registry] #{job_id} not registered: #{inspect(reason)}")
            :skipped
        end
    end
  rescue
    _ -> :skipped
  catch
    :exit, _ -> :skipped
  end

  def register(_, _), do: :skipped

  @spec in_flight(String.t(), String.t(), String.t() | nil) :: [entry()]
  def in_flight(root, capability, requester \\ nil)

  def in_flight(root, capability, requester) when is_binary(root) and is_binary(capability) do
    requester_lineage = if requester, do: lineage_of(requester), else: []

    @name
    |> Registry.lookup({root, capability})
    |> Enum.filter(fn {pid, _} -> Process.alive?(pid) end)
    |> Enum.map(fn {pid, value} -> Map.put(value, :pid, pid) end)
    |> Enum.reject(fn e ->
      e.job_id == requester or
        e.job_id in requester_lineage or
        (is_binary(requester) and requester in e.lineage)
    end)
    |> Enum.sort_by(& &1.since_ms)
  rescue
    e ->
      Crane.FailSoft.record("work_registry.in_flight", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("work_registry.in_flight", {:exit, reason})
      []
  end

  def in_flight(_, _, _), do: []

  @spec all() :: [entry()]
  def all do
    @name
    |> Registry.select([{{:"$1", :"$2", :"$3"}, [], [{{:"$2", :"$3"}}]}])
    |> Enum.filter(fn {pid, _} -> Process.alive?(pid) end)
    |> Enum.map(fn {pid, value} -> Map.put(value, :pid, pid) end)
  rescue
    e ->
      Crane.FailSoft.record("work_registry.all", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("work_registry.all", {:exit, reason})
      []
  end

  @spec lineage_of(String.t() | nil) :: [String.t()]
  def lineage_of(nil), do: []

  def lineage_of(job_id) when is_binary(job_id) do
    case registered_lineage(job_id) do
      [_ | _] = lineage -> lineage
      _ -> walk_meta(job_id, [], 16)
    end
  end

  def lineage_of(_), do: []

  defp registered_lineage(job_id) do
    @name
    |> Registry.select([{{:_, :_, :"$1"}, [], [:"$1"]}])
    |> Enum.find_value([], fn
      %{job_id: ^job_id, lineage: lineage} -> lineage
      _ -> nil
    end)
  rescue
    e ->
      Crane.FailSoft.record("work_registry.registered_lineage", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("work_registry.registered_lineage", {:exit, reason})
      []
  end

  defp walk_meta(nil, acc, _), do: Enum.reverse(acc)
  defp walk_meta(_job_id, acc, 0), do: Enum.reverse(acc)

  defp walk_meta(job_id, acc, hops) do
    if job_id in acc do
      Enum.reverse(acc)
    else
      parent =
        try do
          Crane.ContextBuffer.get_job_meta(job_id)[:parent_job]
        rescue
          _ -> nil
        catch
          :exit, _ -> nil
        end

      walk_meta(parent, [job_id | acc], hops - 1)
    end
  end

  defp capability_of(payload) do
    case get(payload, :capability) do
      c when is_binary(c) and c != "" -> c
      _ -> nil
    end
  end

  defp goal_of(payload) do
    case get(payload, :sub_goal) || get(payload, :goal) do
      g when is_binary(g) -> String.slice(g, 0, 400)
      _ -> nil
    end
  end

  defp get(payload, key) when is_atom(key) do
    Map.get(payload, key) || Map.get(payload, Atom.to_string(key))
  end
end
