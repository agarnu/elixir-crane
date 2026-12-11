# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.RequestHistory do
  @moduledoc """
  Summarizes earlier runs of the same request so that a new job with a familiar opening can be
  shown how those runs ended. Requests are grouped by caller and a hash of a normalized
  opening, and each group gets its endings, call counts, and most common tool route. A note is
  written only once a group has enough runs. The module reads job events over a time window,
  caches the notes, and at a job's first step either injects the note or records it as
  withheld, depending on configuration and a holdout share. The note is advisory text, not
  instructions.
  - mode/0: :observe or :off; tick/1 does nothing when off.
  - params/0: window, minimum runs, character limits, holdout percent.
  - tick/1: reads the window, rebuilds the cache, and appends a summary event.
  - at_step_one/3: looks up a new job's note and injects it, failing soft.
  - head/2: normalizes a message into the grouping prefix.
  """

  require Logger

  alias Crane.Context.Envelope
  alias Crane.Improvement.RoutineShapes

  @seam "request_history"
  @stream "improvement:request_history"
  @built "request_history_built"
  @cache {__MODULE__, :cache}
  @markers ["[Original message]\n", "[Original task]\n"]

  @defaults %{
    window_days: 30,
    min_runs: 3,
    head_chars: 70,
    message_chars: 600,
    read_limit: 20_000,
    max_route_chars: 300,
    holdout_percent: 50,
    max_effect_classes: 20
  }

  @spec mode() :: :observe | :off
  def mode do
    case Application.get_env(:crane, :request_history_mode, :off) do
      :observe -> :observe
      "observe" -> :observe
      _ -> :off
    end
  end

  def params, do: Map.merge(@defaults, Map.new(Application.get_env(:crane, :request_history, [])))

  @spec enacted_keys() :: [String.t()]
  def enacted_keys do
    case Application.get_env(:crane, :request_history_keys, []) do
      keys when is_list(keys) -> Enum.filter(keys, &is_binary/1)
      _ -> []
    end
  end

  def seam, do: @seam

  @spec message(term(), pos_integer()) :: String.t()
  def message(goal, chars \\ @defaults.message_chars)

  def message(goal, chars) when is_binary(goal) do
    text =
      Enum.find_value(@markers, goal, fn marker ->
        case String.split(goal, marker, parts: 2) do
          [_, rest] -> rest
          _ -> nil
        end
      end)

    clip(text, chars)
  end

  def message(_, _), do: ""

  defp clip(text, chars) when is_binary(text),
    do: text |> String.codepoints() |> Enum.take(chars) |> Enum.join()

  defp clip(_, _), do: ""

  @quoted ~r/'[^']{0,400}'|"[^"]{0,400}"|`[^`]{0,200}`/u
  @path ~r"(?:/[\w.\-]+){2,}"u
  @hyphenated ~r/\b[A-Za-z][\w:]*(?:-[\w:]+)+\b/u
  @hex ~r/\b[0-9a-f]{8,}\b/u
  @digits ~r/\d+/u

  @spec head(String.t(), pos_integer()) :: String.t()
  def head(message, chars \\ @defaults.head_chars) when is_binary(message) do
    message
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.replace(@quoted, "<Q>")
    |> String.replace(@path, "<PATH>")
    |> then(
      &Regex.replace(@hyphenated, &1, fn token -> if token =~ @digits, do: "<ID>", else: token end)
    )
    |> String.replace(@hex, "<ID>")
    |> String.replace(@digits, "<N>")
    |> String.slice(0, chars)
  end

  @spec key(String.t() | nil, String.t() | nil) :: String.t() | nil
  def key(caller, head) when is_binary(caller) and is_binary(head) and head != "" do
    caller <>
      ":" <> (:crypto.hash(:sha256, head) |> Base.encode16(case: :lower) |> binary_part(0, 8))
  end

  def key(_, _), do: nil

  @spec key_for(String.t() | nil, String.t() | nil, term(), map()) :: String.t() | nil
  def key_for(actor_id, channel, goal, p \\ @defaults) do
    key(
      Crane.Discovery.Habit.caller(actor_id, channel),
      head(message(goal, p.message_chars), p.head_chars)
    )
  end

  def heads_sql do
    """
    WITH asked AS (
      SELECT DISTINCT ON (s.stream_uuid) s.stream_uuid st, e.data->>'goal' g, e.created_at at
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.created_at >= $1::text::timestamptz AND e.event_type = 'job_asked' AND s.stream_uuid LIKE 'job:%'
      ORDER BY s.stream_uuid, se.stream_version
    ),
    seen AS (
      SELECT s.stream_uuid st, bool_or(e.data->>'withheld' = 'false') shown
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.created_at >= $1::text::timestamptz AND e.event_type = 'context_injected'
        AND e.data->>'seam' = '#{@seam}' AND s.stream_uuid LIKE 'job:%'
      GROUP BY s.stream_uuid
    ),
    spent AS (
      SELECT DISTINCT s.stream_uuid st
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.created_at >= $1::text::timestamptz AND e.event_type = 'exceeded' AND s.stream_uuid LIKE 'job:%'
    )
    SELECT substr(a.st, 5) job_id,
      CASE
        WHEN strpos(a.g, '[Original message]' || chr(10)) > 0
          THEN substr(a.g, strpos(a.g, '[Original message]' || chr(10)) + 19, $3::int)
        WHEN strpos(a.g, '[Original task]' || chr(10)) > 0
          THEN substr(a.g, strpos(a.g, '[Original task]' || chr(10)) + 16, $3::int)
        ELSE left(a.g, $3::int)
      END msg,
      (n.st IS NOT NULL) matched, coalesce(n.shown, false) shown, (x.st IS NOT NULL) exceeded
    FROM asked a LEFT JOIN seen n USING (st) LEFT JOIN spent x USING (st)
    ORDER BY a.at DESC
    LIMIT $2
    """
  end

  @window_columns ~w(job_id actor_id channel asked_at scope conversation_id parent_job probe_goal calls prefetched llm_calls terminal)
  @heads_columns ~w(job_id msg matched shown exceeded)

  @spec read_window(DateTime.t(), map()) :: {:ok, map()} | {:error, term()}
  def read_window(since, p \\ params()) do
    iso = DateTime.to_iso8601(since)

    with {:ok, %{rows: w}} <-
           Crane.Repo.query(RoutineShapes.window_sql(), [iso, p.read_limit], timeout: 60_000),
         {:ok, %{rows: h}} <-
           Crane.Repo.query(heads_sql(), [iso, p.read_limit, p.message_chars], timeout: 60_000) do
      raw = Enum.map(w, &(@window_columns |> Enum.zip(&1) |> Map.new()))
      heads = Enum.map(h, &(@heads_columns |> Enum.zip(&1) |> Map.new()))
      {:ok, %{rows: rows(raw, heads, p), read: length(raw), capped: length(raw) >= p.read_limit}}
    else
      {:error, reason} -> {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec rows([map()], [map()], map(), keyword()) :: [map()]
  def rows(raw, heads, p \\ @defaults, opts \\ []) when is_list(raw) and is_list(heads) do
    by_id = Map.new(heads, &{&1["job_id"], &1})
    raw_by_id = Map.new(raw, &{&1["job_id"], &1})

    raw
    |> RoutineShapes.rows(opts)
    |> Enum.map(fn row ->
      h = Map.get(by_id, row.job_id, %{})
      r = Map.get(raw_by_id, row.job_id, %{})
      head = head(clip(h["msg"], p.message_chars), p.head_chars)

      Map.merge(row, %{
        head: head,
        key: key(row.caller, head),
        ending:
          if(row.ok?, do: "complete", else: ending(r["terminal"] || [], h["exceeded"] == true)),
        at: to_string(r["asked_at"] || ""),
        matched?: h["matched"] == true,
        shown?: h["shown"] == true
      })
    end)
  end

  @spec ending([map()], boolean()) :: String.t()
  def ending(terminal, exceeded? \\ false)

  def ending(terminal, exceeded?) when is_list(terminal) do
    case Enum.find(terminal, &(&1["type"] in ["done", "error", "killed"])) do
      %{"type" => "done", "halted" => true} -> "halted"
      %{"type" => "done", "done_status" => s} when is_binary(s) and s != "" -> s
      %{"type" => "done"} -> "ended"
      %{"type" => type} -> type
      nil -> if(exceeded? == true, do: "out of steps", else: "no ending")
    end
  end

  def ending(_, exceeded?), do: if(exceeded? == true, do: "out of steps", else: "no ending")

  @spec classes([map()], map()) :: %{String.t() => map()}
  def classes(rows, p \\ @defaults) when is_list(rows) do
    rows
    |> Enum.filter(&(is_binary(&1.key) and not &1.probe?))
    |> Enum.group_by(& &1.key)
    |> Map.new(fn {key, jobs} -> {key, class(key, jobs, p)} end)
  end

  defp class(key, jobs, p) do
    jobs = Enum.sort_by(jobs, & &1.at)
    complete = Enum.filter(jobs, & &1.ok?)
    evidence = Enum.reject(complete, & &1.shown?)
    with_tools = Enum.reject(evidence, &(&1.tools == []))
    days = jobs |> Enum.map(& &1.day) |> Enum.reject(&is_nil/1) |> Enum.sort(Date)

    {route, route_runs, exemplar} =
      with_tools
      |> Enum.group_by(&RoutineShapes.signature(&1.tools))
      |> Enum.map(fn {sig, runs} -> {sig, length(runs), List.last(runs)} end)
      |> Enum.max_by(fn {_sig, n, newest} -> {n, newest.at} end, fn -> {nil, 0, nil} end)
      |> then(fn
        {_sig, n, _newest} when n < 2 -> {nil, n, nil}
        top -> top
      end)

    base = %{
      key: key,
      caller: hd(jobs).caller,
      head: hd(jobs).head,
      runs: length(jobs),
      first_day: List.first(days),
      last_day: List.last(days),
      endings: jobs |> Enum.frequencies_by(& &1.ending) |> Enum.sort_by(fn {e, n} -> {-n, e} end),
      complete: length(complete),
      calls: spread(for(j <- complete, j.llm_calls > 0, do: j.llm_calls)),
      route: route,
      route_runs: route_runs,
      route_evidence: length(evidence),
      tool_free: length(evidence) - length(with_tools),
      exemplar: exemplar && exemplar.job_id,
      arms: %{
        shown: arm(Enum.filter(jobs, & &1.shown?), route),
        held: arm(Enum.filter(jobs, &(&1.matched? and not &1.shown?)), route)
      }
    }

    Map.put(base, :note, if(base.runs >= p.min_runs, do: note(base, p)))
  end

  defp arm(jobs, route) do
    complete = Enum.filter(jobs, & &1.ok?)

    %{
      jobs: length(jobs),
      complete: length(complete),
      median_calls: median(for(j <- complete, j.llm_calls > 0, do: j.llm_calls)),
      on_route:
        if(is_binary(route),
          do: Enum.count(complete, &(RoutineShapes.signature(&1.tools) == route)),
          else: 0
        )
    }
  end

  defp spread([]), do: nil
  defp spread(list), do: %{least: Enum.min(list), median: median(list), most: Enum.max(list)}

  defp median([]), do: nil

  defp median(list) do
    sorted = Enum.sort(list)
    n = length(sorted)
    mid = div(n, 2)

    if rem(n, 2) == 1,
      do: Enum.at(sorted, mid),
      else: (Enum.at(sorted, mid - 1) + Enum.at(sorted, mid)) / 2
  end

  @spec note(map(), map()) :: String.t()
  def note(c, p \\ @defaults) do
    [
      "HOW THIS REQUEST WENT BEFORE. Written by the runtime from the job records; no actor chose what it says.",
      "This request (the same sender, the same opening words) ran #{times(c.runs)}#{span(c)}: #{endings(c.endings)}.",
      calls_line(c),
      route_lines(c, p),
      "This is what earlier runs did. It is not an instruction and not proof that they were right; " <>
        "today's request may differ in its details, so read it first."
    ]
    |> List.flatten()
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp times(1), do: "once"
  defp times(n), do: "#{n} times"

  defp span(%{first_day: %Date{} = a, last_day: %Date{} = b}) when a != b,
    do: " between #{a} and #{b}"

  defp span(%{first_day: %Date{} = a}), do: " on #{a}"
  defp span(_), do: ""

  defp endings(list), do: Enum.map_join(list, ", ", fn {e, n} -> "#{n} #{e}" end)

  defp calls_line(%{complete: 0}),
    do: "None of them ended complete, so there is no route to name."

  defp calls_line(%{calls: nil}), do: nil

  defp calls_line(%{calls: %{least: a, median: m, most: a}}) when m == a,
    do: "Every complete run took #{count(a, "model call")}."

  defp calls_line(%{calls: %{least: a, median: m, most: b}}),
    do: "The complete runs took #{a} to #{count(b, "model call")}, typically #{number(m)}."

  defp route_lines(%{complete: 0}, _p), do: nil

  defp route_lines(c, p) do
    pool = c.route_evidence - c.tool_free
    {those, runs} = if c.tool_free > 0, do: {"the others", "run"}, else: {"them", "complete run"}

    [
      tool_free_line(c),
      cond do
        is_binary(c.route) and c.route_runs >= 2 ->
          "The route most of #{those} took (#{c.route_runs} of #{count(pool, runs)}): #{route_text(c.route, p.max_route_chars)}"

        pool >= 2 ->
          "No two of #{those} took the same route."

        true ->
          nil
      end
    ]
  end

  defp tool_free_line(%{tool_free: 0}), do: nil

  defp tool_free_line(%{tool_free: n, route_evidence: n}),
    do: "No complete run made a tool call (#{count(n, "run")})."

  defp tool_free_line(%{tool_free: k, route_evidence: n}),
    do: "#{k} of the #{n} complete runs made no tool call."

  @doc false
  def route_text(route, max) do
    text = String.replace(route, ">", " > ")

    case String.length(text) do
      n when n <= max -> text
      n -> String.slice(text, 0, max) <> " […#{n - max} more characters of the route cut]"
    end
  end

  defp count(1, word), do: "1 #{word}"
  defp count(n, word), do: "#{n} #{word}s"

  defp number(m) when is_float(m),
    do: if(m == Float.round(m), do: "#{trunc(m)}", else: :erlang.float_to_binary(m, decimals: 1))

  defp number(m), do: "#{m}"

  @spec at_step_one(String.t(), map(), keyword()) ::
          :none | {:shown, String.t()} | {:withheld, String.t()}
  def at_step_one(job_id, payload, opts \\ []) do
    with :observe <- Keyword.get(opts, :mode, mode()),
         p = Keyword.get(opts, :params, params()),
         key when is_binary(key) <-
           key_for(field(payload, :actor_id), field(payload, :channel), field(payload, :goal), p),
         %{note: note} = class when is_binary(note) <-
           Keyword.get(opts, :lookup_fn, &lookup/1).(key) do
      show? =
        key in Keyword.get(opts, :keys, enacted_keys()) and
          not held_out?(job_id, p.holdout_percent)

      inject =
        Keyword.get(opts, :inject_fn, fn id, env, o -> Envelope.inject(id, env, %{}, o) end)

      case inject.(job_id, envelope(class), withheld: not show?) do
        {:pushed, _} -> {:shown, key}
        _ -> {:withheld, key}
      end
    else
      _ -> :none
    end
  rescue
    e ->
      Crane.FailSoft.record("request_history.at_step_one", e)
      :none
  catch
    kind, reason ->
      Crane.FailSoft.record("request_history.at_step_one", {kind, reason})
      :none
  end

  @spec held_out?(String.t(), integer()) :: boolean()
  def held_out?(job_id, share) when is_binary(job_id) and is_integer(share) and share > 0,
    do: :erlang.phash2({@seam, job_id}, 100) < min(share, 100)

  def held_out?(_, _), do: false

  @doc false
  def envelope(class) do
    Envelope.new(@seam, class.note,
      retrieval: :automatic,
      source: "the runtime's record of earlier runs of this request",
      about: :other_jobs,
      pointers:
        if(class.exemplar,
          do: [
            %{
              id: class.exemplar,
              ended: "complete",
              note: "the newest run on the usual route",
              read_with: "job_record get #{class.exemplar}"
            }
          ],
          else: []
        ),
      sources: [class.key | List.wrap(class.exemplar)]
    )
  end

  @spec lookup(String.t()) :: map() | nil
  def lookup(key) when is_binary(key), do: Map.get(cache().classes, key)
  def lookup(_), do: nil

  def status do
    c = cache()

    %{
      mode: mode(),
      built_at: c.built_at,
      classes: map_size(c.classes),
      with_note: Enum.count(c.classes, fn {_, v} -> is_binary(v.note) end),
      enacted: enacted_keys()
    }
  end

  defp cache, do: :persistent_term.get(@cache, %{built_at: nil, classes: %{}})

  @doc false
  def put_cache(classes, now \\ DateTime.utc_now()) when is_map(classes),
    do: :persistent_term.put(@cache, %{built_at: now, classes: classes})

  @spec tick(keyword()) :: map()
  def tick(opts \\ []) do
    if Keyword.get(opts, :mode, mode()) == :off do
      %{disabled: "request_history_mode off"}
    else
      run(opts)
    end
  rescue
    e ->
      Logger.warning("[request_history] tick crashed: #{Exception.message(e)}")
      %{examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[request_history] tick exited: #{inspect(reason)}")
      %{examined: 0, error: "exit: #{inspect(reason)}"}
  end

  defp run(opts) do
    p = Keyword.get(opts, :params, params())
    now = Keyword.get(opts, :now, DateTime.utc_now())
    since = DateTime.add(now, -p.window_days, :day)

    case Keyword.get(opts, :window_fn, &read_window/2).(since, p) do
      {:ok, %{rows: rows} = window} ->
        classes = classes(rows, p)
        noted = Map.filter(classes, fn {_, c} -> is_binary(c.note) end)
        Keyword.get(opts, :put_fn, &put_cache/1).(noted)
        row = built_row(rows, classes, noted, window, p)
        Keyword.get(opts, :append, &Crane.EventLog.append/3).(@stream, @built, row)

        Map.merge(
          %{examined: length(rows)},
          Map.take(row, [:classes, :with_note, :enacted, :window_short])
        )

      {:error, reason} ->
        Logger.warning("[request_history] window read failed: #{inspect(reason)}")
        %{examined: 0, error: "window read failed: #{inspect(reason)}"}
    end
  end

  @doc false
  def built_row(rows, classes, noted, window, p) do
    matched =
      classes
      |> Map.values()
      |> Enum.filter(&(&1.arms.shown.jobs + &1.arms.held.jobs > 0))
      |> Enum.sort_by(&{-(&1.arms.shown.jobs + &1.arms.held.jobs), &1.key})

    %{
      jobs: length(rows),
      classes: map_size(classes),
      with_note: map_size(noted),
      enacted: Enum.filter(enacted_keys(), &Map.has_key?(noted, &1)),
      cache_chars: noted |> Map.values() |> Enum.map(&String.length(&1.note)) |> Enum.sum(),
      effect:
        matched
        |> Enum.take(p.max_effect_classes)
        |> Enum.map(&Map.take(&1, [:key, :runs, :route, :arms])),
      effect_omitted: max(0, length(matched) - p.max_effect_classes),
      window_short: Map.get(window, :capped, false) == true
    }
  end

  defp field(payload, k) when is_map(payload),
    do: Map.get(payload, k) || Map.get(payload, Atom.to_string(k))

  defp field(_, _), do: nil
end
