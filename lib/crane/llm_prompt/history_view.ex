# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.LlmPrompt.HistoryView do
  @moduledoc """
  Renders a job's earlier turns as prompt text that fits a token budget. When the full history
  fits, it is returned unchanged. Otherwise each call-and-result pair is reduced step by step,
  from full text to a digest of selected lines, a one-line stub, a summary line, or omission,
  while the most recent pairs and the plan turns are kept. Digests choose lines by scoring for
  identifiers, numbers, paths, failure words, and instruction words, and every reduced entry
  is labelled so the reader can see what is missing. If rendering raises an error, the module
  records it and falls back to plain trimming.
  - render/4 and render_fit/4 return the prompt text, and render_fit/4 also returns a summary
    of the levels used.
  - ladder/4 picks a detail level for each pair until the text fits max_tokens.
  - mode/0 returns :ladder or :drop from the :history_view setting, defaulting to :drop.
  - split_units/1, scores/3, select/3, close_gaps/3, and render_units/2 build the digest of a
    long result.
  """

  alias Crane.LlmPrompt

  @digest_budget 1_500
  @digest_min_body 3_000
  @protect 2
  @gap_chars 140
  @gap_slack 1.25
  @err_stub 200
  @unit_max 320
  @sig_value_chars 64
  @pairable ["tool_call", "observation", "thought"]
  @level_names ["full", "digest", "stub", "line", "drop"]

  @legend "[This job's earlier turns are all listed, but to fit the prompt some results are shown in part or not at all: " <>
            "\"digest\" = some of the result's own lines, word for word, with their line numbers (⋯ marks what is left out); " <>
            "\"not shown\" = the result was read at that turn and is out of view now. Nothing listed here is lost: " <>
            "the same call returns the whole result again. Do not quote or attribute text you cannot see below.]"
  @atom_patterns [
    {:path,
     ~r"(?:(?:/|~/|\./)[\w.\-+@]+(?:/[\w.\-+@]+)+/?|\b[\w\-]+(?:/[\w.\-]+)+\.[A-Za-z0-9]{1,6}\b)"u},
    {:file,
     ~r"\b[\w\-]{3,}\.(?:ex|exs|py|md|json|jsonl|ndjson|png|jpg|jpeg|webp|txt|yaml|yml|sh|csv|log|toml|html|svg)\b"u},
    {:ident,
     ~r"\b(?:[a-z][a-z0-9]*(?:_[a-z0-9]+)+|[A-Za-z][A-Za-z0-9]*(?:-[A-Za-z0-9]+)*-\d[\w\-]*|[A-Z][a-z0-9]+(?:[A-Z][a-z0-9]+)+(?:\.[A-Z]\w+)*|[A-Z]\w+(?:\.[A-Z]\w+)+|[A-Z][A-Z0-9_]{3,})\b"u},
    {:hex, ~r"\b(?=[0-9a-f]*\d)(?=[0-9a-f]*[a-f])[0-9a-f]{6,}\b"u},
    {:num,
     ~r"(?<![A-Za-z0-9_.\-])\d+\.\d+|(?<![A-Za-z0-9_.\-])\d{2,}(?:[.,:]\d+)*(?![A-Za-z0-9_\-])"u},
    {:hash, ~r"#\d{2,5}\b"u},
    {:tick, ~r"`[^`\n]{2,60}`"u}
  ]
  @instr ~r"\b(must|never|always|do not|don't|cannot|can't|only|required|shall|should not|forbidden|not allowed|ensure|make sure|instead of|rather than|unless|before you|after you)\b"iu
  @fail ~r"\b(error|failed|failure|denied|refused|blocked|missing|not found|timeout|timed out|exception|invalid|unavailable|warning|truncated|partial)\b"iu
  @head ~r"^\s*(\#{1,6}\s|\*\*[^*]+\*\*:?\s*$|[A-Z][A-Z _\-]{3,}:|\[[^\]]{2,40}\]\s*$|def |defp |defmodule |class |fn |@doc|@spec)"u
  @sentence_split ~r"(?<=[.!?;])\s+|(?<=\},)(?=\{)"u

  @spec mode() :: :drop | :ladder
  def mode do
    case Application.get_env(:crane, :history_view, :drop) do
      :ladder -> :ladder
      _ -> :drop
    end
  end

  @spec render([map()], integer(), pos_integer(), String.t()) :: String.t()
  def render(turns, max_tokens, clip, pinned \\ ""),
    do: turns |> render_fit(max_tokens, clip, pinned) |> elem(0)

  @spec render_fit([map()], integer(), pos_integer(), String.t()) :: {String.t(), map() | nil}
  def render_fit(turns, max_tokens, clip, pinned \\ "") do
    full = LlmPrompt.format_turns(turns, clip)

    if LlmPrompt.estimate_tokens(full) <= max_tokens do
      {full, nil}
    else
      {text, levels} = ladder(turns, max_tokens, clip, pinned)
      counts = Enum.frequencies_by(levels, fn {_k, l} -> level_name(l) end)

      {text,
       %{
         view: "ladder",
         pairs: map_size(levels),
         levels: Map.merge(Map.new(@level_names, &{&1, 0}), counts)
       }}
    end
  rescue
    e ->
      Crane.FailSoft.record("llm_prompt.history_view", e)
      trimmed = LlmPrompt.trim_history(turns, max_tokens, clip)
      {LlmPrompt.format_turns(trimmed, clip), %{view: "drop_fallback", pairs: nil, levels: %{}}}
  end

  defp level_name(l), do: Atom.to_string(l)

  @doc false
  @spec ladder([map()], integer(), pos_integer(), String.t()) :: {String.t(), map()}
  def ladder(turns, max_tokens, clip, pinned \\ "") do
    plans = Enum.filter(turns, &(&1.role == "plan"))
    plan_text = plan_text(plans, clip)
    pinned = (pinned || "") <> "\n" <> plan_text

    pairs =
      turns
      |> Enum.filter(&(&1.role in @pairable))
      |> Enum.chunk_every(2)
      |> Enum.with_index(1)
      |> Map.new(fn {pair, n} -> {n, view(pair, n, clip, pinned)} end)

    ks = pairs |> Map.keys() |> Enum.sort()
    level = Map.new(ks, &{&1, :full})

    fits? = fn lvl ->
      LlmPrompt.estimate_tokens(compose(plan_text, pairs, ks, lvl)) <= max_tokens
    end

    level =
      if length(ks) < 2 or fits?.(level) do
        level
      else
        protect = Enum.take(ks, -@protect)
        order = ks -- protect

        steps =
          Enum.map(Enum.filter(order, &(pairs[&1].digest != nil)), &{&1, :digest, false}) ++
            Enum.map(order, &{&1, :stub, true}) ++
            Enum.map(order, &{&1, :line, false}) ++
            Enum.flat_map(Enum.drop(protect, -1), fn k ->
              if(pairs[k].digest, do: [{k, :digest, false}], else: []) ++ [{k, :stub, false}]
            end) ++
            Enum.map(Enum.drop(ks, -1), &{&1, :drop, false})

        Enum.reduce_while(steps, level, fn {k, to, keep_small?}, lvl ->
          small? =
            keep_small? and lvl[k] == :full and
              String.length(pairs[k].full) <= String.length(pairs[k].stub) + 300

          if small? or lvl[k] == to do
            {:cont, lvl}
          else
            lvl = Map.put(lvl, k, to)
            if fits?.(lvl), do: {:halt, lvl}, else: {:cont, lvl}
          end
        end)
      end

    {compose(plan_text, pairs, ks, level), level}
  end

  defp view(pair, n, clip, pinned) do
    %{
      full: full_text(pair, n, clip),
      stub: stub_text(pair, n),
      line: line_text(pair, n),
      digest: digest_text(pair, n, clip, pinned),
      key: LlmPrompt.repeat_key(pair),
      call: call_text(pair)
    }
  end

  defp call_text([call | _]), do: LlmPrompt.extract_call(call)

  defp full_text([call, result], n, clip),
    do:
      "Turn #{n}:\nAssistant: #{LlmPrompt.extract_call(call)}\nResult: #{LlmPrompt.extract_result(result, clip)}"

  defp full_text([call], n, _clip),
    do: "Turn #{n}:\nAssistant: #{LlmPrompt.extract_call(call)}\nResult: (pending)"

  defp failure_class(%{meta: meta}) when is_map(meta), do: Map.get(meta, :failure_class)
  defp failure_class(_), do: nil

  defp stub_text([_call] = pair, n), do: full_text(pair, n, 0)

  defp stub_text([_call, result] = pair, n) do
    s = LlmPrompt.format_content(Map.get(result, :content))

    case failure_class(result) do
      nil ->
        {header, _body} = parts(Map.get(result, :content))
        hd = if header == "", do: "", else: "; #{header}"

        "Turn #{n}:\nAssistant: #{call_text(pair)}\nResult: OK — [not shown: #{String.length(s)} chars#{hd}]"

      fc ->
        more = if String.length(s) > @err_stub, do: "…", else: ""

        "Turn #{n}:\nAssistant: #{call_text(pair)}\nResult: ERROR [#{fc}] — #{String.slice(s, 0, @err_stub)}#{more}"
    end
  end

  defp line_text([_call] = pair, n), do: "Turn #{n}: #{signature(pair)} → (pending)"

  defp line_text([_call, result] = pair, n) do
    s = LlmPrompt.format_content(Map.get(result, :content))

    case failure_class(result) do
      nil -> "Turn #{n}: #{signature(pair)} → OK, #{String.length(s)} chars, not shown"
      fc -> "Turn #{n}: #{signature(pair)} → ERROR [#{fc}] #{String.slice(s, 0, 80)}"
    end
  end

  defp signature([%{content: content} | _] = pair) do
    with {:ok, %{"tool" => tool} = call} when is_binary(tool) <- decode(content) do
      params = Map.get(call, "params")
      params = if is_map(params), do: params, else: %{}

      kv =
        params
        |> Enum.map(fn {k, v} -> {to_string(k), v} end)
        |> Enum.sort()
        |> Enum.map(fn {k, v} ->
          v = if is_binary(v), do: v, else: canon(v)

          v =
            if String.length(v) <= @sig_value_chars,
              do: v,
              else: String.slice(v, 0, @sig_value_chars - 1) <> "…"

          "#{k}=#{v}"
        end)

      Enum.join([tool | kv], " ")
    else
      _ -> pair |> call_text() |> String.slice(0, 120)
    end
  end

  defp decode(content) when is_binary(content), do: Jason.decode(content)
  defp decode(%{} = content), do: {:ok, Map.new(content, fn {k, v} -> {to_string(k), v} end)}
  defp decode(_), do: :error

  defp digest_text([_call], _n, _clip, _pinned), do: nil

  defp digest_text([_call, result] = pair, n, clip, pinned) do
    with nil <- failure_class(result),
         {header, body} = parts(Map.get(result, :content)),
         body = String.slice(body, 0, clip),
         true <- String.length(body) >= @digest_min_body do
      units = split_units(body)
      scores = scores(units, body, pinned <> "\n" <> call_text(pair))
      kept = units |> select(scores, @digest_budget) |> close_gaps(units, @digest_budget)
      shown = kept |> Enum.map(&String.length(elem(Enum.at(units, &1), 1))) |> Enum.sum()
      hd = if header == "", do: "", else: header <> "\n"

      "Turn #{n} [digest: #{shown} of #{String.length(body)} chars shown]\n" <>
        "Assistant: #{call_text(pair)}\nResult: OK — #{hd}#{render_units(units, kept)}"
    else
      _ -> nil
    end
  end

  defp plan_text([], _clip), do: ""

  defp plan_text(plans, clip) do
    case LlmPrompt.format_turns(plans, clip) do
      "(no previous turns)" -> ""
      text -> text
    end
  end

  defp compose(plan_text, pairs, ks, level) do
    {rendered, _seen} =
      Enum.reduce(ks, {[], %{}}, fn k, {acc, seen} ->
        p = pairs[k]

        case level[k] do
          :drop ->
            {acc, seen}

          :full ->
            case p.key && Map.fetch(seen, p.key) do
              {:ok, first} ->
                text =
                  "Turn #{k}:\nAssistant: #{p.call}\nResult: identical to Turn #{first} (same call, same result; not printed again)"

                {[{:full, text} | acc], seen}

              _ ->
                seen = if p.key, do: Map.put(seen, p.key, k), else: seen
                {[{:full, p.full} | acc], seen}
            end

          :digest ->
            {[{:digest, p.digest || p.stub} | acc], seen}

          :line ->
            {[{:line, p.line} | acc], seen}

          :stub ->
            {[{:stub, p.stub} | acc], seen}
        end
      end)

    dropped = Enum.count(ks, &(level[&1] == :drop))

    cut =
      if dropped > 0 do
        "[… #{dropped} earlier step(s) of this job are not listed at all: the history was trimmed to fit " <>
          "the prompt. Do not count the turns below as everything this job has done.]\n\n"
      else
        ""
      end

    cut =
      if Enum.any?(ks, &(level[&1] in [:digest, :stub, :line])),
        do: cut <> @legend <> "\n\n",
        else: cut

    blocks =
      rendered
      |> Enum.reverse()
      |> Enum.reduce([], fn
        {:line, text}, [{:line, prev} | rest] -> [{:line, prev <> "\n" <> text} | rest]
        item, acc -> [item | acc]
      end)
      |> Enum.reverse()
      |> Enum.map_join("\n\n", &elem(&1, 1))

    action = cut <> blocks

    cond do
      plan_text == "" and action == "" -> "(no previous turns)"
      plan_text == "" -> action
      action == "" -> plan_text
      true -> plan_text <> "\n" <> action
    end
  end

  @doc false
  def parts(%{ok: true, value: v}) when is_binary(v), do: {"", v}

  def parts(%{ok: true, value: %{} = v}) do
    fields = v |> Enum.map(fn {k, x} -> {to_string(k), x} end) |> Enum.sort()

    {small, big} =
      Enum.split_with(fields, fn {_k, x} ->
        String.length(if(is_binary(x), do: x, else: canon(x))) <= 160
      end)

    header =
      Enum.map_join(small, " · ", fn {k, x} ->
        "#{k}: #{if is_binary(x), do: x, else: canon(x)}"
      end)

    multi? = length(big) > 1

    body =
      Enum.map_join(big, "\n", fn
        {k, x} when is_binary(x) ->
          if multi?, do: "[#{k}]\n#{x}", else: x

        {k, x} when is_list(x) ->
          "[#{k}: #{length(x)} item(s)]\n" <>
            Enum.map_join(x, "\n", fn i -> if is_binary(i), do: i, else: canon(i) end)

        {k, %{} = x} ->
          "[#{k}]\n" <>
            (x
             |> Enum.map(fn {kk, vv} -> {to_string(kk), vv} end)
             |> Enum.sort()
             |> Enum.map_join("\n", fn {kk, vv} ->
               "#{kk}: #{if is_binary(vv), do: vv, else: canon(vv)}"
             end))

        {k, x} ->
          "[#{k}]\n#{canon(x)}"
      end)

    {header, body}
  end

  def parts(content), do: {"", LlmPrompt.format_content(content)}
  defp canon(x), do: x |> ordered() |> Jason.encode!()

  defp ordered(%{} = m) when not is_struct(m) do
    m
    |> Enum.map(fn {k, v} -> {to_string(k), ordered(v)} end)
    |> Enum.sort_by(&elem(&1, 0))
    |> Jason.OrderedObject.new()
  end

  defp ordered(l) when is_list(l), do: Enum.map(l, &ordered/1)
  defp ordered(a) when is_atom(a) and not is_boolean(a) and not is_nil(a), do: Atom.to_string(a)
  defp ordered(x), do: x

  @doc false
  def split_units(body) do
    body
    |> String.split("\n")
    |> Enum.with_index(1)
    |> Enum.flat_map(fn {line, n} ->
      if String.length(line) <= @unit_max do
        [{n, line}]
      else
        {out, buf} =
          @sentence_split
          |> Regex.split(line)
          |> Enum.reduce({[], ""}, fn part, {out, buf} ->
            {out, buf, part} = hard_split(out, buf, part)

            if buf != "" and String.length(buf) + String.length(part) + 1 > @unit_max do
              {[buf | out], part}
            else
              {out, if(buf == "", do: part, else: buf <> " " <> part)}
            end
          end)

        out = if buf == "", do: out, else: [buf | out]
        out |> Enum.reverse() |> Enum.map(&{n, &1})
      end
    end)
  end

  defp hard_split(out, buf, part) do
    if String.length(part) > @unit_max do
      out = if buf == "", do: out, else: [buf | out]
      {head, rest} = String.split_at(part, @unit_max)
      hard_split([head | out], "", rest)
    else
      {out, buf, part}
    end
  end

  @doc false
  def atoms(text) do
    Enum.flat_map(@atom_patterns, fn {kind, rx} ->
      rx |> Regex.scan(text) |> Enum.map(fn [m | _] -> {kind, String.trim(m, "`")} end)
    end)
  end

  @doc false
  def scores(units, body, pinned) do
    counts = body |> atoms() |> Enum.map(&elem(&1, 1)) |> Enum.frequencies()

    Enum.map(units, fn {_n, t} ->
      if String.trim(t) == "" do
        -1.0
      else
        found = atoms(t)
        kinds = found |> Enum.map(&elem(&1, 0)) |> Enum.frequencies()
        set = found |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        new =
          set
          |> Enum.count(&(String.length(&1) >= 3 and not String.contains?(pinned, &1)))
          |> min(5)

        rep = set |> Enum.count(&(Map.get(counts, &1, 0) >= 2)) |> min(4)

        2.0 * new + 1.0 * min(Map.get(kinds, :num, 0), 4) +
          1.0 * min(Map.get(kinds, :path, 0) + Map.get(kinds, :file, 0), 3) +
          0.5 * bool(Regex.match?(@head, t)) + 1.0 * rep +
          1.0 * bool(Regex.match?(@fail, t)) + 0.5 * bool(Regex.match?(@instr, t)) + 0.01
      end
    end)
  end

  defp bool(true), do: 1.0
  defp bool(_), do: 0.0

  @doc false
  def select(units, scores, budget) do
    indexed = units |> Enum.zip(scores) |> Enum.with_index()

    {kept, _used} =
      indexed
      |> Enum.sort_by(fn {{{_n, t}, s}, i} -> {-(s / :math.sqrt(String.length(t) + 40)), i} end)
      |> Enum.reduce({MapSet.new(), 0}, fn {{{_n, t}, s}, i}, {kept, used} ->
        cost = String.length(t) + 8

        if s < 0 or String.trim(t) == "" or used + cost > budget,
          do: {kept, used},
          else: {MapSet.put(kept, i), used + cost}
      end)

    kept |> MapSet.to_list() |> Enum.sort()
  end

  @doc false
  def close_gaps([], _units, _budget), do: []

  def close_gaps(kept, units, budget) do
    len = units |> Enum.with_index() |> Map.new(fn {{_n, t}, i} -> {i, String.length(t)} end)
    used = kept |> Enum.map(&(len[&1] + 8)) |> Enum.sum()

    gaps =
      kept
      |> Enum.zip(tl(kept))
      |> Enum.filter(fn {a, b} -> b - a > 1 end)
      |> Enum.map(fn {a, b} -> {Enum.sum(Enum.map((a + 1)..(b - 1), &(len[&1] + 1))), a, b} end)
      |> Enum.filter(fn {chars, _, _} -> chars <= @gap_chars end)
      |> Enum.sort()

    {set, _used} =
      Enum.reduce_while(gaps, {MapSet.new(kept), used}, fn {chars, a, b}, {set, used} ->
        if used + chars > budget * @gap_slack do
          {:halt, {set, used}}
        else
          {:cont, {Enum.reduce((a + 1)..(b - 1), set, &MapSet.put(&2, &1)), used + chars}}
        end
      end)

    set |> MapSet.to_list() |> Enum.sort()
  end

  @doc false
  def render_units(units, kept) do
    kept = MapSet.new(kept)

    units
    |> Enum.with_index()
    |> Enum.chunk_by(fn {_u, i} -> MapSet.member?(kept, i) end)
    |> Enum.flat_map(fn [{_u, i} | _] = run ->
      if MapSet.member?(kept, i) do
        Enum.map(run, fn {{n, t}, _i} -> "L#{n}: #{t}" end)
      else
        chars = run |> Enum.map(fn {{_n, t}, _i} -> String.length(t) + 1 end) |> Enum.sum()
        {{first, _}, _} = hd(run)
        {{last, _}, _} = List.last(run)
        span = if first == last, do: "L#{first}", else: "L#{first}–L#{last}"
        if chars > 1, do: ["⋯ [#{span}: #{chars} chars not shown]"], else: []
      end
    end)
    |> Enum.join("\n")
  end
end
