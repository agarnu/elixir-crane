# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.WatchSeat.Tap do
  @moduledoc """
  Counts orchestrator events per type and per minute for the watch seat, using ETS tables and
  a persistent on/off flag. Events on the module's own stream are ignored. Events of types
  watched by the restriction-refusal module also have a refusal attempt stored in a bounded
  table. Failures and overflow are tallied in a separate counter instead of raised. Stale
  minute buckets are folded into a single total when a minute is taken.
  - start/0 and stop/0 set collection on or off; on?/0 reports it.
  - count/3 records one event and never raises.
  - take/1 clears one minute's counts and returns them with the stale total.
  - take_refusals/0 drains stored refusal attempts, oldest first.
  - missed_count/0 returns the number of dropped records.
  """

  @table :orchestrator_watch_tap
  @refusals :orchestrator_watch_refusals
  @refusals_max 5_000
  @on_key {__MODULE__, :on}
  @missed_key {__MODULE__, :missed}
  @own_stream "orchestrator:watch"

  def own_stream, do: @own_stream

  @spec start() :: :ok
  def start do
    if :ets.whereis(@table) == :undefined do
      :ets.new(@table, [
        :named_table,
        :public,
        :set,
        write_concurrency: true,
        read_concurrency: false
      ])
    end

    if :ets.whereis(@refusals) == :undefined do
      :ets.new(@refusals, [:named_table, :public, :duplicate_bag, write_concurrency: true])
    end

    if :persistent_term.get(@missed_key, nil) == nil,
      do: :persistent_term.put(@missed_key, :counters.new(1, [:write_concurrency]))

    :persistent_term.put(@on_key, true)
    :ok
  rescue
    ArgumentError -> :persistent_term.put(@on_key, true)
  end

  @spec stop() :: :ok
  def stop do
    :persistent_term.put(@on_key, false)
    :ok
  end

  def on?, do: :persistent_term.get(@on_key, false)

  @spec minute(integer()) :: integer()
  def minute(now_s \\ System.os_time(:second)), do: div(now_s, 60)

  @spec count(String.t(), String.t(), map()) :: :ok
  def count(stream, type, payload \\ %{}) do
    if :persistent_term.get(@on_key, false) and stream != @own_stream do
      type = to_string(type)
      key = {type, minute()}
      :ets.update_counter(@table, key, 1, {key, 0})
      if Crane.Jobs.RestrictionRefusal.watched?(type), do: note_refusal(stream, type, payload)
    end

    :ok
  rescue
    _ -> missed()
  catch
    _, _ -> missed()
  end

  defp note_refusal(stream, type, payload) do
    case Crane.Jobs.RestrictionRefusal.attempt(stream, type, payload) do
      nil ->
        :ok

      attempt ->
        if :ets.info(@refusals, :size) < @refusals_max do
          :ets.insert(@refusals, {attempt.job, System.os_time(:second), attempt})
        else
          missed()
        end
    end
  end

  @spec take_refusals() :: [map()]
  def take_refusals do
    if :ets.whereis(@refusals) == :undefined do
      []
    else
      rows = :ets.tab2list(@refusals)
      Enum.each(rows, fn row -> :ets.delete_object(@refusals, row) end)

      rows
      |> Enum.map(fn {_job, at, attempt} -> Map.put(attempt, :at, at) end)
      |> Enum.sort_by(& &1.at)
    end
  end

  defp missed do
    case :persistent_term.get(@missed_key, nil) do
      nil -> :ok
      ref -> :counters.add(ref, 1, 1)
    end

    :ok
  rescue
    _ -> :ok
  end

  def missed_count do
    case :persistent_term.get(@missed_key, nil) do
      nil -> 0
      ref -> :counters.get(ref, 1)
    end
  end

  @spec take(integer()) :: {%{String.t() => non_neg_integer()}, non_neg_integer()}
  def take(minute) do
    if :ets.whereis(@table) == :undefined do
      {%{}, 0}
    else
      rows = :ets.match_object(@table, {{:_, minute}, :_})
      Enum.each(rows, fn {key, _} -> :ets.delete(@table, key) end)

      stale = :ets.select(@table, [{{{:_, :"$1"}, :"$2"}, [{:<, :"$1", minute - 2}], [:"$2"]}])
      :ets.select_delete(@table, [{{{:_, :"$1"}, :_}, [{:<, :"$1", minute - 2}], [true]}])

      {Map.new(rows, fn {{type, _}, n} -> {type, n} end), Enum.sum(stale)}
    end
  end
end
