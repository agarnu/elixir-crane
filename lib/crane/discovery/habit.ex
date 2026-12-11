# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Discovery.Habit do
  @moduledoc """
  Tracks which tools each caller reaches for most. A caller is a channel and actor pair, and
  the module counts distinct UTC days on which each tool was used, keeping up to 45 recent
  days per pair in a public ETS table. Rankings, counts, and snapshots only consider days
  inside a 30-day window. New observations are appended to the discovery:habits event stream,
  and on startup the table is rebuilt from that stream with retries. restored? reports whether
  that restore finished with a complete window.
  - after_call/4 records a successful tool call using the payload's channel and actor.
  - note/3 records a caller and tool name for a day, persisting it when the entry is new.
  - ranking/2 returns a caller's tool names ordered by distinct in-window days, then most
    recent use.
  - days/3 returns the count of distinct in-window days for one caller and tool.
  - status/0 reports the window size, restore state, and the top 12 tools per caller.
  """

  use GenServer

  use Crane.Introspectable,
    name: "habits",
    summary:
      "what each caller reaches for: per channel/actor, the tools it used most (distinct days in the last 30), " <>
        "which is the order its catalogue keeps entries in full",
    via: :status

  require Logger

  alias Crane.EventLog

  @table :crane_discovery_habits
  @stream "discovery:habits"
  @event "habit_day"
  @window_days 30
  @keep_days 45
  @restore_limit 5_000
  @restore_delay_ms 2_000
  @restore_retry_ms 30_000
  @restore_attempts 5
  @restored_key {__MODULE__, :restored}
  @status_top 12

  @type caller :: String.t()

  def start_link(opts \\ []),
    do: GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))

  def window_days, do: @window_days

  def stream, do: @stream

  @spec caller(String.t() | nil, String.t() | nil) :: caller() | nil
  def caller(actor_id, channel) do
    case {clean(channel), clean(actor_id)} do
      {nil, nil} -> nil
      {ch, actor} -> "#{ch || "-"}/#{actor || "-"}"
    end
  end

  @spec note(caller() | nil, String.t(), keyword()) :: :ok
  def note(caller, name, opts \\ [])

  def note(caller, name, opts) when is_binary(caller) and is_binary(name) and name != "" do
    day = opts |> Keyword.get(:day, Date.utc_today()) |> iso()

    if is_binary(day) and insert_day(caller, name, day) == :new and
         Keyword.get(opts, :persist, true) do
      EventLog.append(@stream, @event, %{caller: caller, name: name, day: day})
    end

    :ok
  end

  def note(_caller, _name, _opts), do: :ok

  @spec after_call(map(), String.t() | nil, map() | nil, map()) :: :ok
  def after_call(payload, tool_name, params, observation)

  def after_call(payload, tool_name, _params, %{ok: true})
      when is_map(payload) and is_binary(tool_name) do
    who = caller(Map.get(payload, :actor_id), Map.get(payload, :channel))
    note(who, tool_name)
  rescue
    e ->
      Crane.FailSoft.record("habit.after_call", e)
      :ok
  end

  def after_call(_payload, _tool_name, _params, _observation), do: :ok

  @spec days(caller() | nil, String.t(), keyword()) :: non_neg_integer()
  def days(caller, name, opts \\ [])

  def days(caller, name, opts) when is_binary(caller) and is_binary(name) do
    cutoff = cutoff(opts)

    case lookup({caller, name}) do
      nil -> 0
      days -> Enum.count(days, &(&1 > cutoff))
    end
  end

  def days(_caller, _name, _opts), do: 0

  @spec ranking(caller() | nil, keyword()) :: [String.t()]
  def ranking(caller, opts \\ [])

  def ranking(caller, opts) when is_binary(caller) do
    cutoff = cutoff(opts)

    caller
    |> rows()
    |> scored(cutoff)
    |> Enum.map(fn {name, _n, _last} -> name end)
  end

  def ranking(_caller, _opts), do: []

  @spec restored?() :: boolean()
  def restored?, do: :persistent_term.get(@restored_key, false) and table_exists?()

  @doc false
  def mark_restored(flag) when is_boolean(flag) do
    if :persistent_term.get(@restored_key, false) != flag,
      do: :persistent_term.put(@restored_key, flag)

    :ok
  end

  @spec snapshot(keyword()) :: %{
          caller() => [%{name: String.t(), days: non_neg_integer(), last: String.t()}]
        }
  def snapshot(opts \\ []) do
    cutoff = cutoff(opts)

    if table_exists?() do
      @table
      |> :ets.tab2list()
      |> Enum.group_by(fn {{caller, _name}, _days} -> caller end, fn {{_caller, name}, days} ->
        {name, days}
      end)
      |> Map.new(fn {caller, pairs} ->
        {caller,
         pairs
         |> scored(cutoff)
         |> Enum.map(fn {name, n, last} -> %{name: name, days: n, last: last} end)}
      end)
      |> Map.reject(fn {_caller, list} -> list == [] end)
    else
      %{}
    end
  end

  @spec status() :: %{
          window_days: pos_integer(),
          restored: boolean(),
          callers: non_neg_integer(),
          by_caller: map()
        }
  def status do
    snap = snapshot()

    %{
      window_days: @window_days,
      restored: restored?(),
      callers: map_size(snap),
      by_caller:
        Map.new(snap, fn {caller, list} ->
          {caller,
           %{
             top: list |> Enum.take(@status_top) |> Enum.map(&"#{&1.name} #{&1.days}d"),
             more: max(length(list) - @status_top, 0)
           }}
        end)
    }
  end

  @spec backfill([map()], keyword()) :: non_neg_integer()
  def backfill(rows, opts \\ []) when is_list(rows) do
    persist? = Keyword.get(opts, :persist, true)

    Enum.count(rows, fn row ->
      caller = get(row, :caller)
      name = get(row, :name)
      day = row |> get(:day) |> iso()

      if is_binary(caller) and is_binary(name) and name != "" and is_binary(day) and
           insert_day(caller, name, day) == :new do
        if persist?,
          do:
            EventLog.append(@stream, @event, %{
              caller: caller,
              name: name,
              day: day,
              backfill: true
            })

        true
      else
        false
      end
    end)
  end

  @doc false
  def reset do
    if table_exists?(), do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc false
  def apply_events(events) when is_list(events) do
    Enum.count(events, fn event ->
      payload = Map.get(event, :payload) || Map.get(event, "payload") || %{}
      caller = get(payload, :caller)
      name = get(payload, :name)
      day = payload |> get(:day) |> iso()

      is_binary(caller) and is_binary(name) and is_binary(day) and
        insert_day(caller, name, day) == :new
    end)
  end

  @impl true
  def init(opts) do
    ensure_table()
    if Keyword.get(opts, :name, __MODULE__) == __MODULE__, do: mark_restored(false)

    if Keyword.get(opts, :restore, true) do
      Process.send_after(
        self(),
        {:restore, 1},
        Keyword.get(opts, :restore_delay_ms, @restore_delay_ms)
      )
    end

    {:ok, %{restored: false}}
  end

  @impl true
  def handle_info({:restore, attempt}, state) do
    case restore() do
      {:ok, n} ->
        if n > 0, do: Logger.info("[habit] restored #{n} day(s) from #{@stream}")
        mark_restored(true)
        {:noreply, %{state | restored: true}}

      {:partial, n} ->
        Logger.warning(
          "[habit] restored #{n} day(s) from #{@stream}, but the page ends inside the #{@window_days}-day window: restored?/0 stays false"
        )

        Crane.FailSoft.record("habit.restore", :page_ends_inside_window)
        {:noreply, state}

      {:error, reason} when attempt < @restore_attempts ->
        Logger.debug("[habit] restore attempt #{attempt} failed: #{inspect(reason)}; retrying")
        Process.send_after(self(), {:restore, attempt + 1}, @restore_retry_ms)
        {:noreply, state}

      {:error, reason} ->
        Crane.FailSoft.record("habit.restore", reason)
        {:noreply, state}
    end
  end

  def handle_info(_msg, state), do: {:noreply, state}

  defp restore do
    case EventLog.fetch(@stream, @restore_limit) do
      {:ok, events, _meta} ->
        n = apply_events(events)
        if whole_window?(events, @restore_limit), do: {:ok, n}, else: {:partial, n}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e ->
      Crane.FailSoft.record("habit.restore", e)
      {:error, e}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @doc false
  def whole_window?(events, limit, opts \\ []) when is_list(events) do
    cutoff = cutoff(opts)

    length(events) < limit or
      Enum.any?(events, fn event ->
        payload = Map.get(event, :payload) || Map.get(event, "payload") || %{}

        case payload |> get(:day) |> iso() do
          day when is_binary(day) -> day <= cutoff
          _ -> false
        end
      end)
  end

  defp insert_day(caller, name, day) do
    if table_exists?() do
      key = {caller, name}
      days = lookup(key) || []

      if day in days do
        :seen
      else
        kept = [day | days] |> Enum.sort(:desc) |> Enum.take(@keep_days)
        :ets.insert(@table, {key, kept})
        :new
      end
    else
      :unavailable
    end
  rescue
    ArgumentError -> :unavailable
  end

  defp rows(caller) do
    if table_exists?() do
      :ets.select(@table, [{{{caller, :"$1"}, :"$2"}, [], [{{:"$1", :"$2"}}]}])
    else
      []
    end
  rescue
    e in ArgumentError ->
      Crane.FailSoft.record("habit.rows", e)
      []
  end

  defp scored(pairs, cutoff) do
    pairs
    |> Enum.map(fn {name, days} ->
      inside = Enum.filter(days, &(&1 > cutoff))
      {name, length(inside), List.first(inside)}
    end)
    |> Enum.reject(fn {_name, n, _last} -> n == 0 end)
    |> Enum.sort(fn {name_a, count_a, last_a}, {name_b, count_b, last_b} ->
      cond do
        count_a != count_b -> count_a > count_b
        last_a != last_b -> last_a > last_b
        true -> name_a <= name_b
      end
    end)
  end

  defp lookup(key) do
    if table_exists?() do
      case :ets.lookup(@table, key) do
        [{_, days}] -> days
        _ -> nil
      end
    end
  rescue
    ArgumentError -> nil
  end

  defp cutoff(opts) do
    opts |> Keyword.get(:today, Date.utc_today()) |> Date.add(-@window_days) |> Date.to_iso8601()
  end

  defp iso(%Date{} = d), do: Date.to_iso8601(d)

  defp iso(day) when is_binary(day) do
    case Date.from_iso8601(day) do
      {:ok, d} -> Date.to_iso8601(d)
      _ -> nil
    end
  end

  defp iso(_), do: nil

  defp get(map, key) when is_map(map), do: Map.get(map, key) || Map.get(map, to_string(key))
  defp get(_map, _key), do: nil

  defp clean(nil), do: nil

  defp clean(value) do
    case value |> to_string() |> String.trim() do
      "" -> nil
      s -> s
    end
  end

  defp ensure_table do
    unless table_exists?() do
      try do
        :ets.new(@table, [:named_table, :ordered_set, :public, read_concurrency: true])
      rescue
        ArgumentError -> :ok
      end
    end

    :ok
  end

  defp table_exists?, do: :ets.whereis(@table) != :undefined
end
