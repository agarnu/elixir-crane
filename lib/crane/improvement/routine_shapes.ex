# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.RoutineShapes do
  @moduledoc """
  Finds recurring tool-use patterns in job history. Jobs are read from the event log and
  grouped by caller and by a normalized tool-call signature in which repeated sequences are
  folded. A group counts as a routine when it meets a gate of distinct days, successful jobs,
  and at least two distinct tools; probe jobs are not counted. Routines are recorded as
  observed events and may open review traces, and traces whose shape no longer passes are
  closed as lapsed. Recently observed shapes are not surfaced again within the resurface
  window.
  - mode/0: :observe or :off, read from application config, defaulting to :off
  - params/0: default thresholds merged with configured overrides
  - signature/1 and tokens/1: build and split the canonical tool signature
  - shapes/2 and routine?/2: group job rows and apply the gate
  - tick/1: run one pass over the window, recording, opening, and closing traces
  """

  require Logger

  alias Crane.Context.Provenance

  @stream "improvement:n5"
  @observed "routine_shape_observed"
  @lapsed "routine_shape_lapsed"
  @trace_kind "routine"
  @memo_read 500
  @max_period 4
  @min_period 2

  @defaults %{
    window_days: 30,
    min_days: 3,
    min_ok_jobs: 3,
    resurface_days: 7,
    max_surfaced_per_tick: 5,
    read_limit: 20_000
  }

  @spec mode() :: :observe | :off
  def mode do
    case Application.get_env(:crane, :routine_shapes_mode, :off) do
      :observe -> :observe
      "observe" -> :observe
      _ -> :off
    end
  end

  @spec params() :: map()
  def params do
    Map.merge(@defaults, Map.new(Application.get_env(:crane, :routine_shapes, [])))
  end

  def stream, do: @stream

  @spec signature([String.t()]) :: String.t()
  def signature(names) when is_list(names) do
    names
    |> Enum.map(&to_string/1)
    |> fold_fixpoint()
    |> Enum.join(">")
  end

  @spec tokens(String.t()) :: [String.t()]
  def tokens(""), do: []

  def tokens(sig) when is_binary(sig) do
    {acc, cur, _depth} =
      sig
      |> String.graphemes()
      |> Enum.reduce({[], [], 0}, fn
        ">", {acc, cur, 0} -> {[cur | acc], [], 0}
        "(", {acc, cur, d} -> {acc, ["(" | cur], d + 1}
        ")", {acc, cur, d} -> {acc, [")" | cur], d - 1}
        g, {acc, cur, d} -> {acc, [g | cur], d}
      end)

    [cur | acc] |> Enum.reverse() |> Enum.map(&(&1 |> Enum.reverse() |> Enum.join()))
  end

  @spec tools_of(String.t()) :: [String.t()]
  def tools_of(sig) when is_binary(sig) do
    sig |> String.split(~r/[>()+]/, trim: true) |> Enum.uniq()
  end

  defp fold_fixpoint(tokens) do
    next = tokens |> collapse() |> fold([])
    if next == tokens, do: tokens, else: fold_fixpoint(next)
  end

  defp collapse(tokens), do: Enum.dedup(tokens)

  defp fold([], acc), do: Enum.reverse(acc)

  defp fold(tokens, acc) do
    case tandem(tokens, @max_period) do
      nil ->
        [t | rest] = tokens
        fold(rest, [t | acc])

      {unit, rest} ->
        fold(rest, ["(" <> Enum.join(unit, ">") <> ")+" | acc])
    end
  end

  defp tandem(_tokens, p) when p < @min_period, do: nil

  defp tandem(tokens, p) do
    {unit, after_first} = Enum.split(tokens, p)

    if length(unit) == p and Enum.take(after_first, p) == unit do
      {unit, drop_copies(after_first, unit, p)}
    else
      tandem(tokens, p - 1)
    end
  end

  defp drop_copies(tokens, unit, p) do
    if Enum.take(tokens, p) == unit, do: drop_copies(Enum.drop(tokens, p), unit, p), else: tokens
  end

  def window_sql do
    """
    WITH ev AS (
      SELECT s.stream_uuid st, e.event_type t, e.data d, e.created_at at, se.stream_version v
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.created_at >= $1::text::timestamptz
        AND e.event_type IN ('job_asked', 'tool_call', 'tool_result', 'routine_prefetch_called',
                             'vendor_llm_call', 'done', 'error', 'killed')
        AND s.stream_uuid LIKE 'job:%'
    ),
    asked AS (
      SELECT DISTINCT ON (st) st, at, d FROM ev WHERE t = 'job_asked' ORDER BY st, v
    ),
    agg AS (
      SELECT st,
        array_agg((CASE WHEN t = 'tool_call' THEN 'c:' ELSE 'r:' END) || coalesce(d->>'tool', '') ORDER BY v)
          FILTER (WHERE t IN ('tool_call', 'tool_result')) calls,
        count(*) FILTER (WHERE t = 'routine_prefetch_called') prefetched,
        count(*) FILTER (WHERE t = 'vendor_llm_call') llm_calls,
        jsonb_agg(jsonb_build_object('type', t, 'done_status', d->'done_status', 'halted', d->'halted')
                  ORDER BY v DESC)
          FILTER (WHERE t IN ('error', 'killed') OR (t = 'done' AND d ? 'steps')) terminal
      FROM ev WHERE st IN (SELECT st FROM asked) GROUP BY st
    )
    SELECT substr(a.st, 5) job_id, a.d->>'actor_id' actor_id, a.d->>'channel' channel, a.at asked_at,
      a.d->>'scope' scope, a.d->>'conversation_id' conversation_id, a.d->>'parent_job' parent_job,
      CASE WHEN a.d->>'goal' ILIKE '%[probe%' THEN a.d->>'goal' END probe_goal,
      coalesce(g.calls, '{}') calls, coalesce(g.prefetched, 0) prefetched,
      coalesce(g.llm_calls, 0) llm_calls, coalesce(g.terminal, '[]'::jsonb) terminal
    FROM asked a LEFT JOIN agg g USING (st)
    ORDER BY a.at DESC
    LIMIT $2
    """
  end

  @columns ~w(job_id actor_id channel asked_at scope conversation_id parent_job probe_goal calls prefetched llm_calls terminal)

  @spec read_window(DateTime.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def read_window(since, limit) do
    case Crane.Repo.query(window_sql(), [DateTime.to_iso8601(since), limit], timeout: 60_000) do
      {:ok, %{rows: rows}} ->
        raw = Enum.map(rows, &(@columns |> Enum.zip(&1) |> Map.new()))

        {:ok,
         %{
           rows: rows(raw),
           read: length(raw),
           capped: length(raw) >= limit,
           oldest_at: raw |> List.last() |> then(&(&1 && &1["asked_at"]))
         }}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec rows([map()], keyword()) :: [map()]
  def rows(raw, opts \\ []) when is_list(raw) do
    by_id = Map.new(raw, &{&1["job_id"], &1})
    outside = Keyword.get(opts, :parent_probe_fn, &safe_probe?/1)

    {rows, _memo} =
      Enum.map_reduce(raw, %{}, fn r, memo ->
        {probe?, memo} = probe_asked?(r, by_id, outside, memo, 0)

        {tools, nested} = top_level(r)

        {%{
           job_id: r["job_id"],
           caller: Crane.Discovery.Habit.caller(r["actor_id"], r["channel"]),
           day: day_of(r["asked_at"]),
           tools: tools,
           nested_calls: nested,
           prefetched_calls: r["prefetched"] || 0,
           ok?: ok?(r["job_id"], r["terminal"] || []),
           llm_calls: r["llm_calls"] || 0,
           probe?: probe?
         }, memo}
      end)

    rows
  end

  defp top_level(%{"calls" => calls}) when is_list(calls) and calls != [] do
    entries = Enum.flat_map(calls, &parse_mark/1)
    flags = nested_flags(entries)
    names = for {:call, t} <- entries, do: t

    {top, nested} =
      names
      |> Enum.zip(flags)
      |> Enum.split_with(fn {_, nested?} -> not nested? end)

    {top |> Enum.map(&elem(&1, 0)) |> Enum.reject(&(&1 == "")), length(nested)}
  end

  defp top_level(r), do: {(r["tools"] || []) |> Enum.reject(&(&1 in [nil, ""])), 0}

  defp parse_mark("c:" <> tool), do: [{:call, tool}]
  defp parse_mark("r:" <> tool), do: [{:result, tool}]
  defp parse_mark(_), do: []

  @spec nested_flags([{:call | :result, String.t()}]) :: [boolean()]
  def nested_flags(entries) when is_list(entries) do
    indexed = Enum.with_index(entries)

    results =
      indexed
      |> Enum.filter(&match?({{:result, _}, _}, &1))
      |> Enum.group_by(fn {{:result, t}, _} -> t end, fn {_, i} -> i end)

    {spans, _seen} =
      indexed
      |> Enum.filter(&match?({{:call, _}, _}, &1))
      |> Enum.map_reduce(%{}, fn {{:call, t}, i}, seen ->
        n = Map.get(seen, t, 0)
        r = results |> Map.get(t, []) |> Enum.at(n, i)
        {{i, min(i, r), max(i, r)}, Map.put(seen, t, n + 1)}
      end)

    Enum.map(spans, fn {ci, lo, hi} ->
      w = hi - lo

      Enum.any?(spans, fn {ci2, lo2, hi2} ->
        ci2 != ci and lo2 < hi and lo < hi2 and (hi2 - lo2 > w or (hi2 - lo2 == w and ci2 < ci))
      end)
    end)
  end

  @max_parent_hops 8
  defp probe_asked?(r, by_id, outside, memo, hops) do
    id = r["job_id"]

    case Map.fetch(memo, id) do
      {:ok, v} ->
        {v, memo}

      :error ->
        parent = r["parent_job"]

        {v, memo} =
          cond do
            r["scope"] == "probe" ->
              {true, memo}

            Provenance.probe_text?(r["probe_goal"]) ->
              {true, memo}

            Provenance.probe_conversation?(r["conversation_id"]) ->
              {true, memo}

            not (is_binary(parent) and parent != "") or hops >= @max_parent_hops ->
              {false, memo}

            Map.has_key?(by_id, parent) ->
              probe_asked?(by_id[parent], by_id, outside, memo, hops + 1)

            true ->
              {outside.(parent) == true, memo}
          end

        {v, Map.put(memo, id, v)}
    end
  end

  defp safe_probe?(job_id) do
    Provenance.probe?(job_id)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp ok?(job_id, terminal) when is_binary(job_id) do
    events = Enum.map(terminal, &%{type: &1["type"], payload: Map.delete(&1, "type")})

    match?({:success, _}, Crane.Orchestrator.PlanStore.job_outcome(job_id, fn _, _ -> events end))
  end

  defp ok?(_, _), do: false

  defp day_of(%DateTime{} = at), do: DateTime.to_date(at)
  defp day_of(%NaiveDateTime{} = at), do: NaiveDateTime.to_date(at)

  defp day_of(at) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} ->
        DateTime.to_date(dt)

      _ ->
        case NaiveDateTime.from_iso8601(at) do
          {:ok, n} -> NaiveDateTime.to_date(n)
          _ -> nil
        end
    end
  end

  defp day_of(_), do: nil

  @spec shapes([map()], keyword()) :: [map()]
  def shapes(rows, _opts \\ []) do
    counted =
      Enum.filter(
        rows,
        &(not &1.probe? and &1.tools != [] and is_binary(&1.caller) and match?(%Date{}, &1.day))
      )

    per_caller = Enum.frequencies_by(counted, & &1.caller)

    counted
    |> Enum.group_by(&{&1.caller, signature(&1.tools)})
    |> Enum.map(fn {{caller, sig}, jobs} ->
      ok = Enum.filter(jobs, & &1.ok?)
      days = ok |> Enum.map(& &1.day) |> Enum.uniq() |> Enum.sort(Date)

      %{
        caller: caller,
        signature: sig,
        days: length(days),
        jobs: length(jobs),
        ok_jobs: length(ok),
        first_day: List.first(days),
        last_day: List.last(days),
        mean_tool_calls: mean(ok, &length(&1.tools)),
        mean_nested_calls: mean(ok, &Map.get(&1, :nested_calls, 0)),
        mean_prefetched_calls: mean(ok, &Map.get(&1, :prefetched_calls, 0)),
        mean_llm_calls: mean(ok, & &1.llm_calls),
        share: Float.round(length(jobs) / per_caller[caller], 3),
        sample_jobs:
          ok |> Enum.sort_by(&{&1.day, &1.job_id}, :desc) |> Enum.take(3) |> Enum.map(& &1.job_id)
      }
    end)
    |> Enum.sort_by(&{-&1.days, -&1.ok_jobs, &1.caller, &1.signature})
  end

  defp mean([], _f), do: 0.0
  defp mean(list, f), do: Float.round(Enum.sum(Enum.map(list, f)) / length(list), 1)

  @spec routine?(map(), map()) :: boolean()
  def routine?(shape, params \\ params()) do
    shape.days >= params.min_days and length(tools_of(shape.signature)) >= 2 and
      shape.ok_jobs >= params.min_ok_jobs
  end

  @spec key(String.t(), String.t()) :: String.t()
  def key(caller, sig) do
    caller <>
      ":" <> (:crypto.hash(:sha256, sig) |> Base.encode16(case: :lower) |> binary_part(0, 8))
  end

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if Keyword.get(opts, :mode, mode()) == :off do
      %{disabled: "routine_shapes_mode off"}
    else
      run(opts)
    end
  rescue
    e ->
      Logger.warning("[routine_shapes] tick crashed: #{Exception.message(e)}")
      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[routine_shapes] tick exited: #{inspect(reason)}")
      %{examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp run(opts) do
    p = Keyword.get(opts, :params, params())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = DateTime.add(now, -p.window_days, :day)
    window_fn = Keyword.get(opts, :window_fn, &read_window/2)

    with {:window, {:ok, %{rows: rows} = window}} <- {:window, window_fn.(since, p.read_limit)},
         {:memo, {:ok, memo_events}} <- {:memo, Keyword.get(opts, :memo_fn, &read_memo/0).()} do
      append = Keyword.get(opts, :append, &Crane.EventLog.append/3)
      open_fn = Keyword.get(opts, :open_fn, &Crane.Trace.open/2)
      close_fn = Keyword.get(opts, :close_fn, &Crane.Trace.close_by/3)
      open_traces = Keyword.get_lazy(opts, :open_traces, &open_routine_traces/0)

      shapes = shapes(rows)
      routines = Enum.filter(shapes, &routine?(&1, p))
      memo = memo(memo_events, now, p.resurface_days)
      open_keys = MapSet.new(open_traces, & &1.key)

      due =
        routines
        |> Enum.reject(&MapSet.member?(memo, key(&1.caller, &1.signature)))
        |> Enum.take(p.max_surfaced_per_tick)

      opened =
        Enum.count(due, fn shape ->
          k = key(shape.caller, shape.signature)
          append.(@stream, @observed, observed_row(shape, k, p))

          if MapSet.member?(open_keys, k) do
            false
          else
            match?({:ok, _, :opened}, open_fn.(@trace_kind, trace_attrs(shape, k, p)))
          end
        end)

      lapsed = if rows == [], do: [], else: lapse(open_traces, shapes, routines, append, close_fn)

      if due != [] or lapsed != [] do
        Logger.info(
          "[routine_shapes] #{length(rows)} jobs, #{length(routines)} routines, " <>
            "#{length(due)} surfaced, #{opened} trace(s) opened, #{length(lapsed)} lapsed"
        )
      end

      %{
        examined: length(rows),
        shapes: length(shapes),
        routines: length(routines),
        surfaced: length(due),
        opened: opened,
        lapsed: length(lapsed),
        open_traces: length(open_traces),
        window_events: Map.get(window, :read, length(rows)),
        window_short: Map.get(window, :capped, false) == true
      }
    else
      {:window, {:error, reason}} ->
        Logger.warning("[routine_shapes] window read failed: #{inspect(reason)}")
        %{examined: 0, error: "window read failed: #{inspect(reason)}"}

      {:memo, {:error, reason}} ->
        Logger.warning("[routine_shapes] memo read failed: #{inspect(reason)}")
        %{examined: 0, error: "memo read failed: #{inspect(reason)}"}

      {step, other} ->
        %{examined: 0, error: "#{step} read returned #{inspect(other) |> String.slice(0, 200)}"}
    end
  end

  defp lapse(open_traces, shapes, routines, append, close_fn) do
    passing = MapSet.new(routines, &key(&1.caller, &1.signature))
    by_key = Map.new(shapes, &{key(&1.caller, &1.signature), &1})

    for t <- open_traces, not MapSet.member?(passing, t.key) do
      days =
        case by_key[t.key] do
          nil -> 0
          s -> s.days
        end

      close_fn.(@trace_kind, t.key, %{reason: "lapsed", days: days})
      src = Map.get(t, :source) || %{}

      append.(@stream, @lapsed, %{
        key: t.key,
        trace_id: Map.get(t, :id),
        caller: src["caller"] || src[:caller],
        signature: src["signature"] || src[:signature],
        days: days
      })

      t.key
    end
  end

  defp observed_row(shape, key, p) do
    shape
    |> Map.merge(%{
      key: key,
      first_day: shape.first_day && Date.to_iso8601(shape.first_day),
      last_day: shape.last_day && Date.to_iso8601(shape.last_day),
      window_days: p.window_days,
      gate: %{
        min_days: p.min_days,
        min_ok_jobs: p.min_ok_jobs,
        min_distinct_tools: 2,
        resurface_days: p.resurface_days
      }
    })
  end

  defp trace_attrs(shape, key, p) do
    %{
      key: key,
      text:
        "#{shape.caller} repeats #{shape.signature} on #{shape.days} of the last #{p.window_days} days " <>
          "(~#{shape.mean_llm_calls} model calls per job)",
      written_by: "routine_shapes",
      source: %{
        type: "routine_shape",
        caller: shape.caller,
        signature: shape.signature,
        days: shape.days,
        jobs: shape.jobs,
        sample_jobs: shape.sample_jobs
      }
    }
  end

  @doc false
  def memo(events, now, resurface_days) do
    cutoff = DateTime.add(now, -resurface_days, :day)

    events
    |> Enum.filter(&(&1.type in [@observed, @lapsed]))
    |> Enum.sort_by(&at_unix/1, :desc)
    |> Enum.uniq_by(&payload_key/1)
    |> Enum.filter(&(&1.type == @observed and after?(&1.at, cutoff)))
    |> MapSet.new(&payload_key/1)
  end

  defp payload_key(%{payload: p}) when is_map(p), do: p["key"] || p[:key]
  defp payload_key(_), do: nil

  defp at_unix(%{at: %DateTime{} = at}), do: DateTime.to_unix(at, :microsecond)

  defp at_unix(%{at: at}) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> DateTime.to_unix(dt, :microsecond)
      _ -> 0
    end
  end

  defp at_unix(_), do: 0

  defp after?(%DateTime{} = at, cutoff), do: DateTime.compare(at, cutoff) == :gt

  defp after?(at, cutoff) when is_binary(at) do
    case DateTime.from_iso8601(at) do
      {:ok, dt, _} -> after?(dt, cutoff)
      _ -> false
    end
  end

  defp after?(_, _), do: false

  defp read_memo do
    case Crane.EventLog.fetch(@stream, @memo_read) do
      {:ok, events, _} -> {:ok, events}
      {:error, reason} -> {:error, reason}
    end
  end

  defp open_routine_traces do
    if Crane.Trace.active?(), do: Crane.Trace.Router.list_open(@trace_kind), else: []
  end
end
