# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Evolution.FixFamilies do
  @moduledoc """
  Groups failed tool calls from recent job event streams into recurring failure families and
  ranks the ones worth fixing. It reads a time window of job events with a SQL query, shapes
  each job with its results and step counts, and marks probe and mentor jobs. A failed call is
  keyed by its tool and a normalized error template, plus the source location the error text
  matches when one is found. Each family is classified by fix class and layer, and ranking
  keeps families that clear job-count and call-rate thresholds.
  - window_sql/0 and read_window/2 query job events for a time window
  - jobs/1 shapes raw rows into job maps
  - measure/2 aggregates failed calls into families
  - classify/1 assigns a fix class and layer
  - rank/3 filters and sorts families and marks which are offerable
  """

  require Logger

  @detour 4
  @min_jobs 3
  @min_calls_per_week 2.0
  @min_gain 2.0
  @max_families 10
  @err_clip 600
  @max_words 28

  def detour, do: @detour

  def window_sql do
    """
    WITH ev AS (
      SELECT s.stream_uuid st, e.event_type t, e.data d, e.created_at at, se.stream_version v
      FROM eventstore.events e
      JOIN eventstore.stream_events se ON se.event_id = e.event_id
      JOIN eventstore.streams s ON s.stream_id = se.stream_id
      WHERE e.created_at >= $1::text::timestamptz
        AND e.event_type IN ('job_asked', 'tool_result', 'report_rework', 'done', 'error', 'killed', 'vendor_llm_call')
        AND s.stream_uuid LIKE 'job:%'
    ),
    asked AS (
      SELECT DISTINCT ON (st) st, at, d FROM ev WHERE t = 'job_asked' ORDER BY st, v
    ),
    agg AS (
      SELECT st,
        jsonb_agg(jsonb_build_object('tool', d->>'tool', 'ok', d->'ok', 'fc', d->>'failure_class',
                                     'err', left(coalesce(d->>'error', ''), #{@err_clip}), 'at', at) ORDER BY v)
          FILTER (WHERE t = 'tool_result') results,
        bool_or(t = 'tool_result' AND (d->>'ok') IS DISTINCT FROM 'true') failed,
        bool_or(t IN ('done', 'error', 'killed')) terminal,
        count(*) FILTER (WHERE t = 'report_rework') reworks,
        count(*) FILTER (WHERE t = 'vendor_llm_call') llm_calls,
        max(CASE WHEN t = 'done' AND jsonb_typeof(d->'steps') = 'number' THEN (d->>'steps')::numeric END) steps
      FROM ev WHERE st IN (SELECT st FROM asked) GROUP BY st
    )
    SELECT substr(a.st, 5) job_id, a.d->>'actor_id' actor_id, a.d->>'channel' channel, a.at asked_at,
      a.d->>'scope' scope, a.d->>'conversation_id' conversation_id, a.d->>'parent_job' parent_job,
      CASE WHEN a.d->>'goal' ILIKE '%[probe%' OR a.d->>'goal' ILIKE '%[mentor%' THEN left(a.d->>'goal', 400) END label_goal,
      CASE WHEN jsonb_typeof(a.d->'max_steps') = 'number' THEN (a.d->>'max_steps')::numeric::int END max_steps,
      g.steps::int steps, coalesce(g.llm_calls, 0) llm_calls, coalesce(g.terminal, false) terminal,
      coalesce(g.reworks, 0) reworks,
      CASE WHEN g.failed THEN g.results END results
    FROM asked a LEFT JOIN agg g USING (st)
    ORDER BY a.at DESC
    LIMIT $2
    """
  end

  @columns ~w(job_id actor_id channel asked_at scope conversation_id parent_job label_goal max_steps steps llm_calls terminal reworks results)

  @spec read_window(DateTime.t(), pos_integer()) :: {:ok, map()} | {:error, term()}
  def read_window(%DateTime{} = since, limit) do
    case Crane.Repo.query(window_sql(), [DateTime.to_iso8601(since), limit], timeout: 60_000) do
      {:ok, %{rows: rows}} ->
        raw = Enum.map(rows, &(@columns |> Enum.zip(&1) |> Map.new()))

        {:ok,
         %{
           jobs: jobs(raw),
           read: length(raw),
           capped: length(raw) >= limit,
           since: DateTime.to_iso8601(since)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  rescue
    e -> {:error, Exception.message(e)}
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  @spec jobs([map()]) :: [map()]
  def jobs(raw) when is_list(raw) do
    by_id = Map.new(raw, &{&1["job_id"], &1})

    Enum.map(raw, fn r ->
      %{
        job_id: r["job_id"],
        actor: r["actor_id"],
        channel: r["channel"],
        asked_at: r["asked_at"],
        scope: scope_of(r, by_id, 0),
        max_steps: int(r["max_steps"]),
        steps: int(r["steps"]),
        llm_calls: int(r["llm_calls"]) || 0,
        terminal: r["terminal"] == true,
        reworks: int(r["reworks"]) || 0,
        results: Enum.map(List.wrap(r["results"]), &result/1)
      }
    end)
  end

  defp result(%{} = r) do
    %{
      tool: r["tool"] || "?",
      ok: r["ok"] in [true, "true"],
      fc: r["fc"],
      err: to_string(r["err"] || ""),
      at: to_string(r["at"] || "")
    }
  end

  defp result(_), do: %{tool: "?", ok: false, fc: nil, err: "", at: ""}

  defp int(n) when is_integer(n), do: n
  defp int(%Decimal{} = d), do: Decimal.to_integer(Decimal.round(d))
  defp int(n) when is_float(n), do: round(n)

  defp int(n) when is_binary(n),
    do:
      (case Integer.parse(n) do
         {i, _} -> i
         _ -> nil
       end)

  defp int(_), do: nil

  @max_hops 8
  defp scope_of(r, by_id, hops) do
    alias Crane.Context.Provenance

    own =
      [
        r["scope"],
        Provenance.text_scope(r["label_goal"]),
        Provenance.conversation_scope(r["conversation_id"])
      ]
      |> Enum.find(&(&1 in ["probe", "mentor"]))

    parent = r["parent_job"]

    cond do
      own == "probe" ->
        "probe"

      own == "mentor" ->
        "mentor"

      hops < @max_hops and is_binary(parent) and Map.has_key?(by_id, parent) ->
        scope_of(by_id[parent], by_id, hops + 1)

      true ->
        nil
    end
  rescue
    _ -> nil
  end

  @spec step_capped?(map()) :: boolean()
  def step_capped?(%{max_steps: m} = job) when is_integer(m) and m > 0 do
    cond do
      is_integer(job.steps) -> job.steps >= m
      job.terminal == false -> job.llm_calls >= m
      true -> false
    end
  end

  def step_capped?(_), do: false

  @spec template(String.t(), String.t() | nil) :: String.t()
  def template(tool, err) do
    e =
      (err || "")
      |> then(&Regex.replace(~r/`[^`]*`/, &1, "`S`"))
      |> then(&Regex.replace(~r/'[^']*'/, &1, "'S'"))
      |> then(&Regex.replace(~r/"[^"]*"/, &1, "\"S\""))
      |> then(&Regex.replace(~r{/[\w./\-]+}, &1, "<path>"))
      |> then(&Regex.replace(~r/\b(job|pipe|nb|task|topic|fork)-[\w-]+/, &1, "<id>"))
      |> then(&Regex.replace(~r/\d+(\.\d+)?/, &1, "N"))
      |> then(&Regex.replace(~r/\s+/, &1, " "))
      |> String.trim()
      |> String.downcase()

    case String.split(e, ": ", parts: 2) do
      [head, inner] ->
        if length(String.split(head)) >= 5,
          do: "#{tool}|#{words(head, 7)} : #{words(inner, 6)}",
          else: "#{tool}|#{words(e, 7)}"

      _ ->
        "#{tool}|#{words(e, 7)}"
    end
  end

  defp words(s, n), do: s |> String.split() |> Enum.take(n) |> Enum.join(" ")

  @spec family_key(String.t(), String.t(), map(), (String.t() -> map() | nil)) ::
          {String.t(), map()}
  def family_key(tool, err, cache, locate_fn \\ &locate/1) do
    t = template(tool, err)

    case Map.fetch(cache, t) do
      {:ok, key} ->
        {key, cache}

      :error ->
        loc = locate_fn.(err)

        loc =
          case {loc, String.split(err || "", ": ", parts: 2)} do
            {%{file: f}, [_, inner]} ->
              case locate_fn.(inner) do
                %{file: f2} = inner_loc when f2 != f -> inner_loc
                _ -> loc
              end

            _ ->
              loc
          end

        key =
          if loc,
            do: "#{tool}@#{String.replace_prefix(loc.file, "lib/crane/", "")}:#{loc.line}",
            else: t

        {key, Map.put(cache, t, key)}
    end
  end

  @frag_reject ~r/["'`\\]|\/\w|\d{3,}|job-|pipe-/

  @spec locate(String.t() | nil, keyword()) :: map() | nil
  def locate(err, opts \\ []) do
    search = Keyword.get(opts, :search_fn, &search_source/1)
    ws = (err || "") |> String.split() |> Enum.take(@max_words)

    Enum.reduce_while([5, 4, 3], nil, fn n, _ ->
      frags =
        if length(ws) >= n,
          do: ws |> Enum.chunk_every(n, 1, :discard) |> Enum.map(&Enum.join(&1, " ")),
          else: []

      found =
        Enum.reduce_while(frags, nil, fn frag, best ->
          if String.length(frag) < 14 or Regex.match?(@frag_reject, frag) do
            {:cont, best}
          else
            hits = search.(frag) |> Enum.uniq() |> Enum.sort()

            cond do
              length(hits) == 1 ->
                {:halt, {:unique, hd(hits)}}

              hits != [] and best == nil and length(Enum.uniq_by(hits, &elem(&1, 0))) == 1 ->
                {:cont, hd(hits)}

              true ->
                {:cont, best}
            end
          end
        end)

      case found do
        {:unique, {f, l}} -> {:halt, %{file: f, line: l}}
        {f, l} -> {:halt, %{file: f, line: l}}
        nil -> {:cont, nil}
      end
    end)
  rescue
    e ->
      Crane.FailSoft.record("fix_families.locate", e)
      nil
  end

  defp search_source(frag) do
    {blob, starts} = source_blob()

    :binary.matches(blob, frag)
    |> Enum.map(fn {pos, _} -> line_at(blob, starts, pos) end)
    |> Enum.reject(&is_nil/1)
  end

  defp source_blob do
    case :persistent_term.get({__MODULE__, :blob}, nil) do
      nil ->
        chunks = Crane.SourceIndex.index().chunks |> Enum.sort_by(&{&1.path, &1.l1})

        {parts, starts, _} =
          Enum.reduce(chunks, {[], [], 0}, fn c, {io, st, pos} ->
            piece = c.text <> "\n\u0000\n"
            {[io, piece], [{pos, c.path, c.l1} | st], pos + byte_size(piece)}
          end)

        built = {IO.iodata_to_binary(parts), starts |> Enum.reverse() |> List.to_tuple()}
        :persistent_term.put({__MODULE__, :blob}, built)
        built

      built ->
        built
    end
  end

  defp line_at(blob, starts, pos) do
    case bsearch(starts, pos, 0, tuple_size(starts) - 1, nil) do
      nil ->
        nil

      {start, path, l1} ->
        before = binary_part(blob, start, pos - start)
        {path, l1 + length(:binary.matches(before, "\n"))}
    end
  end

  defp bsearch(_t, _pos, lo, hi, best) when lo > hi, do: best

  defp bsearch(t, pos, lo, hi, best) do
    mid = div(lo + hi, 2)
    {start, _, _} = entry = elem(t, mid)

    if start <= pos,
      do: bsearch(t, pos, mid + 1, hi, entry),
      else: bsearch(t, pos, lo, mid - 1, best)
  end

  @spec measure([map()], keyword()) :: map()
  def measure(jobs, opts \\ []) do
    locate_fn = Keyword.get(opts, :locate_fn, &locate/1)
    exclude = Keyword.get(opts, :exclude_scopes, ["probe"])
    cache0 = Keyword.get_lazy(opts, :cache, &cached/0)

    {fams, total, cache, with_fail} =
      Enum.reduce(jobs, {%{}, 0, cache0, 0}, fn job, {fams, total, cache, nfail} ->
        if job.scope in exclude or job.results == [] or Enum.all?(job.results, & &1.ok) do
          {fams, total, cache, nfail}
        else
          {fams, total, cache} = measure_job(job, fams, total, cache, locate_fn)
          {fams, total, cache, nfail + 1}
        end
      end)

    if map_size(cache) > map_size(cache0) and not Keyword.has_key?(opts, :cache),
      do: remember(cache)

    %{families: fams, total: total, jobs_with_failures: with_fail}
  end

  defp measure_job(job, fams, total, cache, locate_fn) do
    seq = List.to_tuple(job.results)
    n = tuple_size(seq)

    {fams, total, cache, _okc, _met} =
      Enum.reduce(0..(n - 1)//1, {fams, total, cache, %{}, %{}}, fn i,
                                                                    {fams, total, cache, okc, met} ->
        c = elem(seq, i)

        if c.ok do
          {fams, total, cache, Map.update(okc, c.tool, 1, &(&1 + 1)), met}
        else
          {key, cache} = family_key(c.tool, c.err, cache, locate_fn)
          later = for j <- (i + 1)..(n - 1)//1, do: elem(seq, j)
          same = Enum.find_index(later, &(&1.tool == c.tool))

          {kind, lost} =
            cond do
              same == nil -> {:none, 1}
              Enum.at(later, same).ok -> {:rep, 1 + if(same < @detour, do: same, else: 0)}
              true -> {:bad, 1}
            end

          met = Map.update(met, key, 1, &(&1 + 1))
          again = if met[key] > 1, do: 1, else: 0

          d =
            Map.get(fams, key, empty())
            |> Map.update!(:n, &(&1 + 1))
            |> Map.update!(:jobs, &MapSet.put(&1, job.job_id))
            |> Map.update!(:slip, &(&1 + if(Map.get(okc, c.tool, 0) > 0, do: 1, else: 0)))
            |> Map.update!(kind, &(&1 + 1))
            |> Map.update!(:again, &(&1 + again))
            |> Map.update!(:detour, &(&1 + lost - 1))
            |> Map.update!(:lost, &(&1 + lost))
            |> Map.update!(:last, &max(&1, String.slice(c.at, 0, 10)))
            |> Map.update!(:err, &(&1 || c.err))
            |> Map.update!(:fc, &(&1 || c.fc))
            |> Map.update!(:tool, &(&1 || c.tool))
            |> Map.update!(:actors, &Map.update(&1, job.actor || "?", 1, fn x -> x + 1 end))
            |> Map.update!(:channels, &Map.update(&1, job.channel || "?", 1, fn x -> x + 1 end))
            |> Map.update!(:probe, &(&1 + if(job.scope == "probe", do: 1, else: 0)))
            |> Map.update!(:mentor, &(&1 + if(job.scope == "mentor", do: 1, else: 0)))
            |> Map.update!(:job_ids, &Enum.take(Enum.uniq(&1 ++ [job.job_id]), 5))

          {Map.put(fams, key, d), total + 1, cache, okc, met}
        end
      end)

    {fams, total, cache}
  end

  defp empty do
    %{
      n: 0,
      jobs: MapSet.new(),
      slip: 0,
      rep: 0,
      bad: 0,
      none: 0,
      again: 0,
      detour: 0,
      lost: 0,
      last: "",
      err: nil,
      fc: nil,
      tool: nil,
      actors: %{},
      channels: %{},
      probe: 0,
      mentor: 0,
      job_ids: []
    }
  end

  defp cached, do: :persistent_term.get({__MODULE__, :located}, %{})
  defp remember(cache), do: :persistent_term.put({__MODULE__, :located}, cache)

  @state_re ~r/no longer|not enough|already|timed out|busy|unavailable/i

  @spec classify(map()) :: {String.t(), String.t()}
  def classify(%{n: n} = d) when n > 0 do
    slip = d.slip / n
    none = d.none / n
    rep = d.rep / n
    bad = d.bad / n

    cond do
      d.fc == "execution" and rep < 0.5 and Regex.match?(@state_re, d.err || "") ->
        {"state",
         "not a text problem (timing or resource); a refusal that ends the retry is the only text part"}

      none + bad >= 0.85 and slip <= 0.2 ->
        {"dead_end",
         "the tool never succeeds for these jobs: catalogue route or action set (the refusal names the route that works)"}

      slip >= 0.6 and rep >= 0.8 ->
        {"slip", "the job had used the tool correctly: tolerant input if unambiguous, else leave"}

      d.fc == "not_found" ->
        {"wrong_reference", "a path or id from the goal: upstream of the tool"}

      rep >= 0.8 ->
        {"one_call_repair",
         "the refusal already works: tolerant input only if a safe default exists"}

      true ->
        {"unclear_refusal", "jobs do not recover: reword the refusal as the exact next call"}
    end
  end

  @spec rank(map(), number(), keyword()) :: map()
  def rank(%{families: fams}, days, opts \\ []) do
    weeks = max(days, 1) / 7.0
    min_jobs = Keyword.get(opts, :min_jobs, @min_jobs)
    max = Keyword.get(opts, :max, @max_families)

    rows =
      fams
      |> Enum.filter(fn {_key, d} ->
        MapSet.size(d.jobs) >= min_jobs and d.lost / weeks >= @min_calls_per_week
      end)
      |> Enum.map(fn {key, d} ->
        calls = d.lost / weeks
        {class, layer} = classify(d)

        gain =
          case class do
            "slip" -> 0.0
            "dead_end" -> d.lost / weeks
            _ -> (d.again + d.detour) / weeks
          end

        {offerable, bar} = bar(class, gain)

        %{
          key: key,
          tool: d.tool,
          class: class,
          layer: layer,
          jobs: MapSet.size(d.jobs),
          failures: d.n,
          repaired: d.rep,
          repaired_share: Float.round(d.rep / d.n, 2),
          repeats: d.again,
          calls_per_week: Float.round(calls, 1),
          gain: Float.round(gain, 1),
          last: d.last,
          error: d.err,
          top_actors: top(d.actors),
          top_channels: top(d.channels),
          probe_share: Float.round(d.probe / d.n, 2),
          mentor_share: Float.round(d.mentor / d.n, 2),
          job_ids: d.job_ids,
          origin: origin_of(d.channels),
          offerable: offerable,
          bar: bar
        }
      end)
      |> Enum.sort_by(&{-&1.gain, -&1.calls_per_week, &1.key})

    %{rows: Enum.take(rows, max), considered: length(rows), dropped: max(length(rows) - max, 0)}
  end

  @spec origin_of(map()) :: String.t()
  def origin_of(channels) when is_map(channels) do
    channels
    |> Map.keys()
    |> Enum.map(&Crane.Trace.channel_origin(if &1 == "?", do: "unknown-channel", else: &1))
    |> Crane.Trace.least_trusted()
  end

  @spec error_class(term()) :: String.t()
  def error_class(fc) do
    case fc
         |> to_string()
         |> String.downcase()
         |> String.replace(~r/[^a-z0-9_]/, "")
         |> String.slice(0, 40) do
      "" -> "unclassified"
      c -> c
    end
  end

  defp bar("one_call_repair", _gain), do: {false, "the refusal already works"}

  defp bar(class, _gain) when class in ["state", "wrong_reference"],
    do: {false, "not a text problem (#{class})"}

  defp bar(_class, gain) when gain < @min_gain,
    do:
      {false,
       "under the bar (a fix at its layer removes #{Float.round(gain * 1.0, 1)} < #{@min_gain} calls a week)"}

  defp bar(_class, _gain), do: {true, nil}

  defp top(freq),
    do:
      freq
      |> Enum.sort_by(fn {k, v} -> {-v, k} end)
      |> Enum.take(3)
      |> Enum.map(fn {k, v} -> "#{k} (#{v})" end)
end
