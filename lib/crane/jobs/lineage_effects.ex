# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.LineageEffects do
  @moduledoc """
  Tracks external effects of tool calls that have already completed, keyed by a correlation
  root shared across related jobs, so that another job working on the same request can see the
  action was already done. Completed effects are held in ETS for 24 hours. The module also
  manages short-lived in-flight claims (120 seconds) per job and single-use disarm markers,
  and it builds the denial text returned when a repeated or in-flight call is blocked. Errors
  are recorded and produce empty results instead of raising.
  - root_for/2 derives the root from the payload's correlation fields or from the job id.
  - record/4 stores completed effects from turns and skips exact duplicates.
  - repeat_of/5 finds a matching effect recorded by a different job.
  - claim/5 and release/5 coordinate in-flight tool calls.
  - disarm/6 marks a one-time override as used, and reset/0 clears all tables.
  """

  @table :crane_lineage_effects
  @ttl_ms 24 * 60 * 60 * 1000
  @claims :crane_lineage_effect_claims
  @claim_ttl_ms 120_000
  @disarms :crane_effect_disarms

  @type entry :: %{
          tool: String.t(),
          identity: map(),
          step: integer() | nil,
          job_id: String.t(),
          root: String.t(),
          at_ms: integer(),
          at: String.t()
        }

  @spec init_table() :: :ok
  def init_table, do: ensure_table()

  @doc false
  def ensure_table do
    ensure(@table, :bag)
    ensure(@claims, :set)
    ensure(@disarms, :set)
  end

  defp ensure(name, type) do
    case :ets.whereis(name) do
      :undefined ->
        try do
          :ets.new(name, [:named_table, :public, type, read_concurrency: true])
          :ok
        rescue
          ArgumentError -> :ok
        end

      _ ->
        :ok
    end
  end

  @spec root_for(map(), String.t()) :: String.t()
  def root_for(payload, job_id) when is_map(payload) and is_binary(job_id) do
    get(payload, :correlation_root) || get(payload, :correlation_id) || "job:#{job_id}"
  end

  def root_for(_payload, job_id) when is_binary(job_id), do: "job:#{job_id}"

  @spec record(String.t(), String.t(), [map()], keyword()) :: [entry()]
  def record(root, job_id, turns, opts \\ [])
      when is_binary(root) and is_binary(job_id) and is_list(turns) do
    ensure_table()
    now_ms = System.system_time(:millisecond)
    prune(root, now_ms)

    turns
    |> Crane.Jobs.EffectLedger.completed(Keyword.take(opts, [:decl_fn]))
    |> Enum.map(fn e ->
      entry =
        %{
          tool: e.tool,
          identity: e.identity,
          step: e[:step],
          job_id: job_id,
          root: root,
          at_ms: now_ms,
          at: DateTime.utc_now() |> DateTime.to_iso8601()
        }
        |> Map.merge(Map.take(e, [:stamps, :output]))

      unless Enum.any?(
               entries(root),
               &(&1.tool == e.tool and &1.identity == e.identity and &1.job_id == job_id and
                   &1[:stamps] == e[:stamps])
             ) do
        :ets.insert(@table, {root, entry})
      end

      entry
    end)
  rescue
    e ->
      Crane.FailSoft.record("lineage_effects.record", e)
      []
  end

  @spec entries(String.t(), keyword()) :: [entry()]
  def entries(root, opts \\ [])

  def entries(root, opts) when is_binary(root) do
    except = Keyword.get(opts, :except)

    case :ets.whereis(@table) do
      :undefined ->
        []

      _ ->
        @table
        |> :ets.lookup(root)
        |> Enum.map(&elem(&1, 1))
        |> Enum.reject(&(except != nil and &1.job_id == except))
        |> Enum.sort_by(& &1.at_ms)
    end
  rescue
    e ->
      Crane.FailSoft.record("lineage_effects.entries", e)
      []
  end

  def entries(_, _), do: []

  @spec repeat_of(String.t(), String.t(), String.t(), map(), keyword()) :: entry() | nil
  def repeat_of(root, job_id, tool_name, params, opts \\ []) do
    case entries(root, except: job_id) do
      [] ->
        nil

      others ->
        Crane.Jobs.EffectLedger.repeat_of(
          others,
          tool_name,
          params || %{},
          Keyword.take(opts, [:decl_fn])
        )
    end
  rescue
    _ -> nil
  end

  @spec claim(String.t(), String.t(), String.t(), map(), keyword()) :: :ok | {:in_flight, map()}
  def claim(root, job_id, tool_name, params, opts \\ []) do
    case claim_key(root, tool_name, params, opts) do
      {:ok, key} ->
        ensure_table()
        take(key, job_id, Keyword.get(opts, :now_ms, System.system_time(:millisecond)), 2)

      :error ->
        :ok
    end
  rescue
    _ -> :ok
  end

  @spec release(String.t(), String.t(), String.t(), map(), keyword()) :: :ok
  def release(root, job_id, tool_name, params, opts \\ []) do
    with {:ok, key} <- claim_key(root, tool_name, params, opts),
         ref when ref != :undefined <- :ets.whereis(@claims) do
      :ets.match_delete(@claims, {key, job_id, :_})
    end

    :ok
  rescue
    _ -> :ok
  end

  defp claim_key(root, tool_name, params, opts) when is_binary(root) and is_binary(tool_name) do
    case Crane.Jobs.EffectLedger.identity_of(
           tool_name,
           params || %{},
           Keyword.take(opts, [:decl_fn])
         ) do
      {:ok, identity} -> {:ok, {root, tool_name, identity}}
      _ -> :error
    end
  end

  defp claim_key(_, _, _, _), do: :error

  defp take(_key, _job_id, _now_ms, 0), do: :ok

  defp take({root, tool, identity} = key, job_id, now_ms, tries) do
    if :ets.insert_new(@claims, {key, job_id, now_ms}) do
      :ok
    else
      case :ets.lookup(@claims, key) do
        [{^key, ^job_id, _}] ->
          :ok

        [{^key, _other, at} = stale] when now_ms - at > @claim_ttl_ms ->
          :ets.delete_object(@claims, stale)
          take(key, job_id, now_ms, tries - 1)

        [{^key, other, at}] ->
          {:in_flight,
           %{
             tool: tool,
             identity: identity,
             job_id: other,
             root: root,
             at_ms: at,
             at: at |> DateTime.from_unix!(:millisecond) |> DateTime.to_iso8601(),
             in_flight: true
           }}

        [] ->
          take(key, job_id, now_ms, tries - 1)
      end
    end
  end

  @spec denial_message(entry() | map()) :: String.t()
  def denial_message(%{tool: tool, identity: identity, in_flight: true} = entry) do
    ident =
      identity
      |> Enum.sort()
      |> Enum.map_join(", ", fn {k, v} -> "#{k}: #{v |> to_string() |> String.slice(0, 200)}" end)

    who = Map.get(entry, :job_id) || "another job"
    at = if Map.get(entry, :at), do: " (started #{String.slice(entry.at, 11, 8)} UTC)", else: ""

    "'#{tool}'" <>
      if(ident != "", do: "(#{ident})", else: "") <>
      " is being done right now by #{who}#{at}, another job working on this same request — doing " <>
      "it too would duplicate it for the recipient. Do not retry it. If your work produced a NEW " <>
      "result, act on that one; otherwise call done and report that #{who} is delivering it."
  end

  @already_completed_lead " was already completed by "

  @spec already_completed_lead() :: String.t()
  def already_completed_lead, do: @already_completed_lead

  def denial_message(%{tool: tool, identity: identity} = entry) do
    ident =
      identity
      |> Enum.sort()
      |> Enum.map_join(", ", fn {k, v} -> "#{k}: #{v |> to_string() |> String.slice(0, 200)}" end)

    keys = identity |> Map.keys() |> Enum.sort() |> Enum.join(" + ")
    who = Map.get(entry, :job_id) || "another job"
    at = if Map.get(entry, :at), do: " at #{String.slice(entry.at, 11, 8)} UTC", else: ""

    "'#{tool}'" <>
      if(ident != "", do: "(#{ident})", else: "") <>
      @already_completed_lead <>
      "#{who}#{at}, another job working on this same request — the " <>
      "action has really happened outside crane, and doing it again would duplicate it for the " <>
      "recipient. Only a different #{if keys == "", do: "call", else: keys} would change this answer. " <>
      "If your work produced a NEW result, act on that one; otherwise the goal is met for this " <>
      "action — call done and report what was delivered, by whom, and where."
  end

  @spec disarm(String.t(), String.t(), map(), String.t(), String.t(), keyword()) ::
          :ok | {:used, map()}
  def disarm(scope, tool_name, identity, job_id, reason, opts \\ []) do
    ensure_table()
    now_ms = Keyword.get(opts, :now_ms, System.system_time(:millisecond))
    key = {scope, tool_name, identity}
    at = DateTime.utc_now() |> DateTime.to_iso8601()

    case :ets.lookup(@disarms, key) do
      [{^key, _, _, _, taken_ms} = stale] when now_ms - taken_ms > @ttl_ms ->
        :ets.delete_object(@disarms, stale)

      _ ->
        :ok
    end

    if :ets.insert_new(@disarms, {key, job_id, reason, at, now_ms}) do
      :ok
    else
      case :ets.lookup(@disarms, key) do
        [{^key, who, why, when_at, _}] -> {:used, %{job_id: who, reason: why, at: when_at}}
        _ -> {:used, %{job_id: nil, reason: nil, at: nil}}
      end
    end
  rescue
    _ -> {:used, %{job_id: nil, reason: "unavailable", at: nil}}
  end

  @spec reset() :: :ok
  def reset do
    for t <- [@table, @claims, @disarms],
        :ets.whereis(t) != :undefined,
        do: :ets.delete_all_objects(t)

    :ok
  end

  defp prune(root, now_ms) do
    @table
    |> :ets.lookup(root)
    |> Enum.each(fn {_root, e} = obj ->
      if now_ms - e.at_ms > @ttl_ms, do: :ets.delete_object(@table, obj)
    end)
  rescue
    _ -> :ok
  end

  defp get(map, key) when is_atom(key) do
    case Map.get(map, key) || Map.get(map, Atom.to_string(key)) do
      r when is_binary(r) and r != "" -> r
      _ -> nil
    end
  end
end
