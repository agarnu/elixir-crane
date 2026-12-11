# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Naming do
  @moduledoc """
  Suggests registered names for an unknown name that a caller attempted. Given the attempted
  string and a list of candidates (plain names, or maps with params and parameter
  descriptions), it scores each candidate by spelling, containment, typo distance,
  Jaro-Winkler similarity, shared words, and shared parameters, then returns the best matches
  with a reason for each. It also builds the 'is not a registered' error text, including notes
  when the attempted name is a parameter or a value of an existing tool, and parses that text
  back into its kind and name. Thresholds and wording depend on the kind of thing being named,
  and internal errors are recorded and produce empty results instead of raising.
  - near/3 returns up to k scored candidates for an attempted name.
  - best/3 returns the single top match or nil.
  - hint/3 and message/4 build the not-registered text with suggestions.
  - miss/1 parses that text back into its noun and name.
  - mode/2 and kinds/0 expose per-kind settings such as list limits and match floors.
  """

  alias Crane.Discovery.Lexical

  @type candidate ::
          String.t()
          | %{
              required(:name) => String.t(),
              optional(:params) => [String.t()],
              optional(:text) => String.t()
            }
  @type near :: %{name: String.t(), score: float(), why: atom() | tuple()}

  @marker_re ~r/`([^`]+)` is not a registered ([a-z][a-z _-]*?)\./

  @modes %{
    tool: %{
      noun: "tool",
      k: 3,
      list_max: 0,
      narrow:
        "The tools you can call are the ones listed in your prompt, by their exact names; to find one by what it does, call find_capability with a verb and an object (e.g. 'caption an image')."
    },
    capability: %{
      noun: "capability",
      k: 5,
      list_max: 60,
      narrow: "To find who declares one, call find_capability with what you need done."
    },
    actor: %{
      noun: "actor",
      k: 5,
      list_max: 12,
      narrow: "To see who exists, call find_capability with '*'."
    },
    handbook: %{
      noun: "handbook",
      k: 5,
      list_max: 20,
      narrow: "Call handbooks with no path to list what exists."
    },
    template: %{
      noun: "template",
      k: 5,
      list_max: 20,
      narrow: "Call find_capability with '*' to list the templates."
    },
    store: %{noun: "data store", k: 5, list_max: 12, narrow: "list_stores shows them."},
    action: %{noun: "action", k: 3, list_max: 12, narrow: ""},
    job_id: %{
      noun: "sub-job of this job",
      k: 5,
      list_max: 12,
      narrow: "",
      jw_floor: 0.95,
      prefix_min: 0
    },
    generic: %{noun: "name", k: 5, list_max: 12, narrow: ""}
  }

  @defaults %{
    jw_floor: 0.834,
    short_jw_floor: 0.77,
    mistype_ratio: 0.25,
    word_floor: 0.5,
    contain_min: 4,
    prefix_min: 6,
    frame_reserve: 40
  }

  @spec mode(atom(), keyword()) :: map()
  def mode(kind, opts \\ []) do
    @defaults
    |> Map.merge(Map.get(@modes, kind, @modes.generic))
    |> Map.put(:kind, if(Map.has_key?(@modes, kind), do: kind, else: :generic))
    |> Map.merge(Map.new(opts))
  end

  def kinds, do: Map.keys(@modes)

  @spec near(String.t(), [candidate()], keyword()) :: [near()]
  def near(attempted, candidates, opts \\ []) when is_binary(attempted) and is_list(candidates) do
    m = mode(Keyword.get(opts, :kind, :generic), opts)
    a = String.trim(attempted)

    passed =
      opts
      |> Keyword.get(:passed, [])
      |> Enum.map(&to_string/1)
      |> Enum.map(&compact/1)
      |> MapSet.new()

    ac = compact(a)
    a_words = words(a)

    cands =
      candidates
      |> Enum.map(&normalize_candidate/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq_by(& &1.name)

    df =
      cands
      |> Enum.flat_map(fn c -> c.params |> Enum.map(&compact/1) |> Enum.uniq() end)
      |> Enum.frequencies()

    wdf =
      cands
      |> Enum.flat_map(fn c -> c.name |> words() |> MapSet.to_list() end)
      |> Enum.frequencies()

    rare = max(1, div(length(cands), 10))

    cands
    |> Enum.map(fn c -> score(a, ac, a_words, c, passed, df, {wdf, rare}, m) end)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(&{-&1.score, why_rank(&1.why), &1.name})
    |> Enum.take(Map.get(m, :k, 5))
  rescue
    e ->
      Crane.FailSoft.record("naming.near", e)
      []
  end

  @spec best(String.t(), [candidate()], keyword()) :: near() | nil
  def best(attempted, candidates, opts \\ []),
    do: attempted |> near(candidates, Keyword.put(opts, :k, 1)) |> List.first()

  defp score(a, ac, a_words, c, passed, df, wrare, m) do
    structural =
      cond do
        ac != "" and Enum.any?(c.params, &(compact(&1) == ac)) ->
          {1.0, {:param_of, c.name, Enum.find(c.params, &(compact(&1) == ac))}}

        ac != "" and value_of(a, c) ->
          {0.95, {:value_of, c.name, value_of(a, c)}}

        true ->
          params_signal(c, passed, df)
      end

    string = string_score(a, ac, a_words, c.name, wrare, m)

    case {structural, string} do
      {nil, nil} ->
        nil

      {s, nil} ->
        finish(c.name, s)

      {nil, s} ->
        finish(c.name, s)

      {{s1, why1}, {s2, why2}} ->
        if s1 >= s2, do: finish(c.name, {s1, why1}), else: finish(c.name, {s2, why2})
    end
  end

  defp finish(name, {score, why}), do: %{name: name, score: Float.round(score * 1.0, 3), why: why}
  @params_floor 0.34
  defp params_signal(c, passed, df) do
    if MapSet.size(passed) > 0 do
      w = fn key -> 1 / Map.get(df, key, 1) end
      shared = Enum.filter(c.params, &MapSet.member?(passed, compact(&1)))
      shared_w = shared |> Enum.map(&w.(compact(&1))) |> Enum.sum()
      passed_w = passed |> Enum.map(w) |> Enum.sum()

      if shared != [] and shared_w >= @params_floor and shared_w / passed_w >= 0.6,
        do: {0.5 + 0.4 * min(1.0, shared_w / passed_w), {:params, c.name, shared}}
    end
  end

  defp string_score(a, ac, a_words, name, {wdf, rare}, m) do
    nc = compact(name)
    nw = words(name)

    [
      words_signal(a, a_words, nw, name, wdf, rare, m.word_floor),
      if(ac != "" and ac == nc, do: {1.0, :spelling}),
      contains(ac, nc, m.contain_min),
      typo(ac, nc, m.mistype_ratio),
      similar(ac, nc, m),
      prefix(ac, nc, m.prefix_min)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.max_by(&elem(&1, 0), fn -> nil end)
  end

  defp contains(ac, nc, min) do
    {short, long} = if String.length(ac) <= String.length(nc), do: {ac, nc}, else: {nc, ac}

    if String.length(short) >= min and short != long and String.contains?(long, short),
      do: {0.75 + 0.2 * String.length(short) / String.length(long), :contains}
  end

  defp typo(ac, nc, ratio) when ac != "" and nc != "" do
    len = max(String.length(ac), String.length(nc))
    allowed = max(1, ceil(ratio * String.length(ac)))
    d = damerau_levenshtein(ac, nc)
    if d > 0 and d <= allowed, do: {0.9 - 0.3 * d / len, :typo}
  end

  defp typo(_, _, _), do: nil

  defp similar(ac, nc, m) when ac != "" and nc != "" do
    floor = if String.length(ac) > 3, do: m.jw_floor, else: m.short_jw_floor
    jw = jaro_winkler(ac, nc)
    if jw >= floor and jw < 1.0, do: {0.6 + 0.15 * (jw - floor) / (1.0 - floor), :similar}
  end

  defp similar(_, _, _), do: nil

  defp word_overlap(a_words, nw, floor) do
    if MapSet.size(a_words) > 0 and MapSet.size(nw) > 0 do
      j = MapSet.size(MapSet.intersection(a_words, nw)) / MapSet.size(MapSet.union(a_words, nw))
      if j >= floor, do: {0.55 + 0.3 * (j - floor) / (1.0 - floor), :words}
    end
  end

  defp words_signal(a, a_words, nw, name, wdf, rare, floor) do
    case word_overlap(a_words, nw, floor) || rare_word(a_words, nw, wdf, rare) do
      {s, :words} -> {s + head_bonus(a, name), :words}
      _ -> nil
    end
  end

  defp rare_word(a_words, nw, wdf, rare) do
    shared = a_words |> MapSet.intersection(nw) |> Enum.filter(&(Map.get(wdf, &1, 0) <= rare))
    if shared != [], do: {0.7, :words}
  end

  defp head_bonus(a, name) do
    case {last_word(a), last_word(name)} do
      {h, h} when is_binary(h) -> 0.05
      _ -> 0.0
    end
  end

  defp last_word(text) do
    text
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1 \\2")
    |> String.replace(["/", "_", "-", ".", ":"], " ")
    |> Lexical.tokens()
    |> List.last()
  end

  defp prefix(ac, nc, min) when min > 0 do
    if String.length(ac) >= min and String.length(nc) >= min and ac != nc and
         String.starts_with?(nc, String.slice(ac, 0, min)),
       do: {0.6, :prefix}
  end

  defp prefix(_, _, _), do: nil

  defp value_of(a, %{param_text: texts}) do
    key = String.downcase(a)

    Enum.find_value(texts, fn {param, text} ->
      if is_binary(text) and
           Regex.match?(~r/(?<![a-z0-9_])#{Regex.escape(key)}(?![a-z0-9_])/i, text),
         do: param
    end)
  end

  defp value_of(_, _), do: nil

  defp why_rank({:param_of, _, _}), do: 0
  defp why_rank({:value_of, _, _}), do: 1
  defp why_rank(:spelling), do: 2
  defp why_rank({:params, _, _}), do: 3
  defp why_rank(:typo), do: 4
  defp why_rank(:contains), do: 5
  defp why_rank(:similar), do: 6
  defp why_rank(:words), do: 7
  defp why_rank(:prefix), do: 8
  defp why_rank(_), do: 9

  defp normalize_candidate(name) when is_binary(name),
    do: %{name: name, params: [], param_text: []}

  defp normalize_candidate(%{name: name} = c) when is_binary(name) do
    params =
      (Map.get(c, :params) || [])
      |> Enum.map(fn
        %{name: n} -> n
        %{"name" => n} -> n
        n when is_binary(n) -> n
        _ -> nil
      end)
      |> Enum.filter(&is_binary/1)
      |> Enum.reject(&String.starts_with?(&1, "__"))

    texts =
      (Map.get(c, :params) || [])
      |> Enum.flat_map(fn
        %{name: n, description: d} when is_binary(n) and is_binary(d) -> [{n, d}]
        %{"name" => n, "description" => d} when is_binary(n) and is_binary(d) -> [{n, d}]
        _ -> []
      end)

    %{name: name, params: params, param_text: texts}
  end

  defp normalize_candidate(_), do: nil

  @spec message(String.t(), String.t(), [candidate()], keyword()) :: String.t()
  def message(prefix, attempted, candidates, opts \\ []) when is_binary(prefix) do
    prefix <>
      hint(attempted, candidates, Keyword.put(opts, :prefix_length, String.length(prefix)))
  end

  @spec hint(String.t(), [candidate()], keyword()) :: String.t()
  def hint(attempted, candidates, opts \\ []) when is_binary(attempted) and is_list(candidates) do
    m = mode(Keyword.get(opts, :kind, :generic), opts)
    a = String.trim(attempted)

    names =
      candidates
      |> Enum.map(&normalize_candidate/1)
      |> Enum.reject(&is_nil/1)
      |> Enum.map(& &1.name)

    near = near(a, candidates, opts)
    lead = if Keyword.has_key?(opts, :prefix_length), do: " — ", else: ""

    head = lead <> "`#{clip(a, 80)}` is not a registered #{m.noun}."
    record = record_text(a, Keyword.get(opts, :records, []), Keyword.get(opts, :record_note))
    did = candidates_text(near, m)

    extra =
      case Keyword.get(opts, :extra) do
        text when is_binary(text) and text != "" -> " " <> String.trim(text)
        _ -> ""
      end

    room =
      Crane.LlmPrompt.error_clip() - m.frame_reserve - Keyword.get(opts, :prefix_length, 0) -
        String.length(head <> record <> did <> extra)

    head <> record <> did <> extra <> set_text(names, near, m, room)
  rescue
    e ->
      Crane.FailSoft.record("naming.hint", e)
      ""
  end

  @spec miss(term()) :: {String.t(), String.t()} | nil
  def miss(error) when is_binary(error) do
    case Regex.run(@marker_re, error) do
      [_, name, noun] -> {String.trim(noun), name}
      _ -> nil
    end
  end

  def miss(_), do: nil

  @spec summary([near()]) :: String.t()
  def summary([]), do: ""
  def summary(near), do: Enum.map_join(near, "; ", &"`#{&1.name}` (#{reason(&1.why)})")

  defp candidates_text([], _m), do: ""

  defp candidates_text([%{why: {:param_of, tool, param}} | _] = near, m) do
    rest = near |> tl() |> Enum.filter(&is_tuple(&1.why)) |> candidates_text_plain(m)

    " `#{param}` is a PARAMETER of `#{tool}`, not a #{m.noun} of its own — call `#{tool}` with `#{param}`." <>
      if(rest == "", do: "", else: " Otherwise did you mean:" <> rest)
  end

  defp candidates_text([%{why: {:value_of, tool, param}} | _] = near, m) do
    rest = near |> tl() |> Enum.filter(&is_tuple(&1.why)) |> candidates_text_plain(m)

    " It is a value of `#{tool}`'s `#{param}` parameter, not a #{m.noun} of its own — call `#{tool}` with `#{param}`." <>
      if(rest == "", do: "", else: " Otherwise did you mean:" <> rest)
  end

  defp candidates_text(near, m), do: " Did you mean:" <> candidates_text_plain(near, m)

  defp candidates_text_plain([], _m), do: ""

  defp candidates_text_plain(near, _m) do
    " " <> Enum.map_join(near, "; ", &"`#{&1.name}` (#{reason(&1.why)})") <> "?"
  end

  defp reason(:spelling), do: "the registered spelling"
  defp reason(:prefix), do: "starts the same way"
  defp reason(:contains), do: "contains the name you gave"
  defp reason(:typo), do: "a close spelling"
  defp reason(:similar), do: "a similar name"
  defp reason(:words), do: "shares its words"

  defp reason({:params, _, shared}),
    do: "takes the params you passed: " <> Enum.join(shared, ", ")

  defp reason({:param_of, tool, _}), do: "a parameter of #{tool}"
  defp reason({:value_of, tool, param}), do: "a value of #{tool}'s #{param}"
  defp reason(other), do: inspect(other)

  defp record_text(_a, [], _note), do: ""

  defp record_text(a, records, note) do
    if Enum.any?(records, &(compact(&1) == compact(a))) do
      " " <>
        (note ||
           "A directory record of that id exists, but it is not a tool and not an agent: its capabilities describe what the system does internally, not a service you can request.")
    else
      ""
    end
  end

  defp set_text([], _near, _m, _room), do: ""

  defp set_text(names, near, m, room) do
    sorted = Enum.sort_by(names, &String.downcase/1)
    inline = " The registered #{plural(m.noun)} are: " <> Enum.join(sorted, ", ") <> "."
    narrow = if m.narrow == "", do: "", else: " " <> m.narrow

    cond do
      length(sorted) <= m.list_max and String.length(inline) <= room -> inline
      near == [] -> " There are #{length(sorted)} registered #{plural(m.noun)}." <> narrow
      true -> narrow
    end
  end

  defp plural(noun) do
    cond do
      String.ends_with?(noun, "s") -> noun
      String.ends_with?(noun, "y") -> String.slice(noun, 0..-2//1) <> "ies"
      true -> noun <> "s"
    end
  end

  defp clip(text, n),
    do: if(String.length(text) > n, do: String.slice(text, 0, n - 1) <> "…", else: text)

  @spec compact(String.t()) :: String.t()
  def compact(text) when is_binary(text),
    do: text |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, "")

  def compact(other), do: other |> to_string() |> compact()

  @spec words(String.t()) :: MapSet.t()
  def words(text) when is_binary(text) do
    text
    |> String.replace(~r/([a-z0-9])([A-Z])/, "\\1 \\2")
    |> String.replace(["/", "_", "-", ".", ":"], " ")
    |> Lexical.tokens()
    |> MapSet.new()
  end

  @spec damerau_levenshtein(String.t(), String.t()) :: non_neg_integer()
  def damerau_levenshtein(a, b) when is_binary(a) and is_binary(b) do
    la = String.graphemes(a) |> List.to_tuple()
    lb = String.graphemes(b) |> List.to_tuple()
    na = tuple_size(la)
    nb = tuple_size(lb)

    cond do
      na == 0 -> nb
      nb == 0 -> na
      true -> osa(la, lb, na, nb)
    end
  end

  defp osa(la, lb, na, nb) do
    row0 = 0..nb |> Enum.to_list() |> List.to_tuple()

    {_, last} =
      Enum.reduce(1..na, {nil, row0}, fn i, {prev2, prev} ->
        ai = elem(la, i - 1)

        {row, _} =
          Enum.reduce(1..nb, {[i], i}, fn j, {acc, left} ->
            bj = elem(lb, j - 1)
            cost = if ai == bj, do: 0, else: 1
            d = min(min(elem(prev, j) + 1, left + 1), elem(prev, j - 1) + cost)

            d =
              if i > 1 and j > 1 and ai == elem(lb, j - 2) and elem(la, i - 2) == bj,
                do: min(d, elem(prev2, j - 2) + 1),
                else: d

            {[d | acc], d}
          end)

        {prev, row |> Enum.reverse() |> List.to_tuple()}
      end)

    elem(last, nb)
  end

  @spec jaro_winkler(String.t(), String.t()) :: float()
  def jaro_winkler(a, b) when is_binary(a) and is_binary(b) do
    j = String.jaro_distance(a, b)

    if j < 0.7 do
      j
    else
      prefix =
        a
        |> String.graphemes()
        |> Enum.zip(String.graphemes(b))
        |> Enum.take_while(fn {x, y} -> x == y end)
        |> length()
        |> min(4)

      j + prefix * 0.1 * (1 - j)
    end
  end
end
