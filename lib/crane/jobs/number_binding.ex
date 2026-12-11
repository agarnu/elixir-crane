# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.NumberBinding do
  @moduledoc """
  Checks numeric claims in a job's model-written text against the counts that earlier
  event_stats tool results actually produced. It reads the job's turns, derives bound counts
  from successful event_stats observations, extracts number and noun pairs from the text, and
  reports claims whose number matches only counts with a different label or unit. Numbers that
  already appear in the goal, plans, context summaries, or tool call parameters are treated as
  accounted for.
  - counted/2 turns an event_stats result into {number, key, unit, labels} entries.
  - misbound/3 returns findings for claims that no same-labelled count supports. The
    :report_number_binding config key (default true) turns this off.
  - claims/1 extracts number and noun pairs from text, skipping small numbers and common unit
    words.
  - detail/1 renders a finding as a sentence, listing alternative counts from the same job
    when present.
  - tools/0 lists the tool names this module reads.
  """

  alias Crane.Jobs.NumberProvenance

  @not_nouns ~w(of and the to in on at for or was were is are with out from by a an as than more less
                times per total chars characters bytes kb mb gb seconds second ms minutes minute
                hours hour days day weeks steps step px tokens x)
  @generic ~w(count counts total number id ids n num value values distinct group groups field per
              of the and by a an all any)
  @event_words ~w(event entry record row occurrence item hit write append log line activity)
  @claim_re ~r/(?<![\w.\/#-])(\d{1,3}(?:,\d{3})+|\d+)(?![\d.,]*\d)(?!\.\d)\s+(?:(?:new|distinct|unique|separate|different|real|actual|individual|total)\s+)?([A-Za-z][A-Za-z_-]+)/u
  @part_break ~r/,\s+(?:and|but|while|whereas|yet)\s+|;\s+|\s+[—–]\s+/u

  @spec counted(term(), term()) :: [{String.t(), String.t(), String.t(), [String.t()]}]
  def counted("event_stats", value) do
    value = map_of(value)
    filters = map_of(field(value, :filters))
    type_labels = filters |> field(:event_type) |> words()

    case field(value, :operation) do
      op when op in ["count", "group_by_type", "group_by_day"] ->
        count =
          case int(field(value, :count)) do
            nil -> []
            n -> [{n, "count", "event", type_labels}]
          end

        count ++
          Enum.map(groups(field(value, :groups)), fn {k, n} -> {n, k, "event", type_labels} end)

      "count_distinct" ->
        unit = to_string(field(filters, :field) || "value")

        case int(field(value, :count_distinct)) do
          nil -> []
          n -> [{n, "count_distinct", unit, []}]
        end

      _ ->
        []
    end
  rescue
    e ->
      Crane.FailSoft.record("number_binding.counted", e)
      []
  end

  def counted(_tool, _value), do: []

  @spec tools() :: [String.t()]
  def tools, do: ["event_stats"]

  @spec misbound(term(), [map()], term()) :: [map()]
  def misbound(result_text, turns, goal \\ nil)

  def misbound(result_text, turns, goal) when is_binary(result_text) and is_list(turns) do
    if Application.get_env(:crane, :report_number_binding, true) do
      {entries, other} = read(turns, goal)
      claims = claims(result_text)

      if entries == [] or claims == [] do
        []
      else
        claims
        |> Enum.flat_map(fn {n, noun, clause} ->
          own = Enum.filter(entries, &(&1.n == n))
          clause_words = clause |> words() |> MapSet.new()

          cond do
            own == [] -> []
            MapSet.member?(other, n) -> []
            Enum.any?(own, &bound?(&1, clause_words)) -> []
            true -> [finding(n, noun, clause, own, entries)]
          end
        end)
        |> Enum.uniq_by(& &1.n)
      end
    else
      []
    end
  rescue
    e ->
      Crane.FailSoft.record("number_binding.misbound", e)
      []
  end

  def misbound(_, _, _), do: []

  @doc false
  def claims(text) do
    text
    |> clauses()
    |> Enum.flat_map(&String.split(&1, @part_break, trim: true))
    |> Enum.flat_map(fn clause ->
      @claim_re
      |> Regex.scan(clause)
      |> Enum.flat_map(fn [_, num, noun] ->
        n = String.replace(num, ",", "")

        with {i, ""} <- Integer.parse(n),
             true <- i >= 10,
             false <- String.downcase(noun) in @not_nouns do
          [{Integer.to_string(i), noun, clause}]
        else
          _ -> []
        end
      end)
    end)
  end

  defp clauses(text) do
    text
    |> String.split(~r/(?<=[.!?])\s+|\n+/u, trim: true)
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  defp read(turns, goal) do
    other0 = all_tokens(goal)

    Enum.reduce(turns, {[], other0}, fn t, {entries, other} ->
      meta = field(t, :meta) || %{}
      tool = field(meta, :tool_name)

      case field(t, :role) do
        role when role in ["plan", "context_summary"] ->
          {entries, MapSet.union(other, all_tokens(field(t, :content)))}

        "observation" ->
          content = field(t, :content)

          cond do
            tool == "done" or not NumberProvenance.evidence?(t) ->
              {entries, other}

            tool in tools() and is_map(content) and field(content, :ok) == true ->
              value = field(content, :value)
              found = counted(tool, value)
              step = field(meta, :step)

              new =
                Enum.map(found, fn {n, k, u, l} ->
                  %{n: n, key: to_string(k), unit: u, labels: l, tool: tool, step: step}
                end)

              {entries ++ new, MapSet.union(other, all_tokens(rest(tool, value)))}

            true ->
              {entries, MapSet.union(other, all_tokens(content))}
          end

        "tool_call" ->
          if tool == "done" or tool == "file_write" or NumberProvenance.model_text_tool?(tool),
            do: {entries, other},
            else: {entries, MapSet.union(other, all_tokens(call_params(field(t, :content))))}

        _ ->
          {entries, other}
      end
    end)
  end

  defp rest("event_stats", value) do
    value = map_of(value)
    keys = value |> field(:groups) |> groups() |> Enum.map(&elem(&1, 0))

    value
    |> Map.drop([:count, "count", :count_distinct, "count_distinct", :groups, "groups"])
    |> Map.put(:group_keys, keys)
  end

  defp rest(_, value), do: value

  defp all_tokens(v) do
    toks = NumberProvenance.tokens(v)

    [toks.percents, toks.decimals, toks.small, toks.areas]
    |> Enum.reduce(toks.counts, &MapSet.union/2)
  end

  defp bound?(entry, clause_words) do
    labels =
      [entry.key | entry.labels]
      |> Enum.flat_map(&words/1)
      |> Kernel.++(unit_words(entry.unit))
      |> Enum.reject(&(&1 in @generic))
      |> MapSet.new()

    Enum.any?(labels, &MapSet.member?(clause_words, &1))
  end

  defp unit_words("event"), do: @event_words
  defp unit_words(unit), do: words(unit)

  defp finding(n, noun, clause, [first | _] = own, entries) do
    noun_stem = stem(noun)

    alternatives =
      entries
      |> Enum.filter(&(&1.n != n and noun_stem in words(&1.key) and noun_stem not in @generic))
      |> Enum.uniq_by(&{&1.key, &1.n})
      |> Enum.take(2)

    %{
      n: n,
      noun: noun,
      clause: clause,
      tool: first.tool,
      step: first.step,
      key: first.key,
      unit: first.unit,
      occurrences: length(own),
      alternatives: Enum.map(alternatives, &Map.take(&1, [:key, :n, :step]))
    }
  end

  @spec detail(map()) :: String.t()
  def detail(%{n: n, noun: noun, tool: tool, step: step, key: key, unit: unit} = f) do
    what = if unit == "event", do: "events", else: "distinct #{unit} values"
    where = if key in ["count", "count_distinct"], do: "", else: "group #{key}, "

    "#{n} is #{possessive(tool)} count of #{what} (#{where}step #{step}), not of #{noun}" <>
      case Map.get(f, :alternatives, []) do
        [] ->
          ""

        alts ->
          "; this job's own results give " <>
            Enum.map_join(alts, ", ", &"#{&1.key}=#{&1.n} (step #{&1.step})")
      end
  end

  @spec possessive(String.t()) :: String.t()
  def possessive(name), do: if(String.ends_with?(name, "s"), do: name <> "'", else: name <> "'s")
  defp words(nil), do: []

  defp words(s) do
    ~r/[A-Za-z]+/u
    |> Regex.scan(to_string(s))
    |> Enum.map(fn [w] -> stem(w) end)
    |> Enum.reject(&(String.length(&1) < 2))
  end

  @doc false
  def stem(w) do
    w = String.downcase(w)

    w =
      cond do
        String.ends_with?(w, "ies") and byte_size(w) > 4 ->
          String.slice(w, 0..-4//1) <> "y"

        String.ends_with?(w, "sses") ->
          String.slice(w, 0..-3//1)

        String.ends_with?(w, "s") and not String.ends_with?(w, "ss") and byte_size(w) > 3 ->
          String.slice(w, 0..-2//1)

        true ->
          w
      end

    cond do
      String.ends_with?(w, "ed") and byte_size(w) > 5 -> String.slice(w, 0..-3//1)
      String.ends_with?(w, "ing") and byte_size(w) > 6 -> String.slice(w, 0..-4//1)
      true -> w
    end
  end

  defp groups(s) when is_binary(s) do
    s
    |> String.split(~r/,\s+/u, trim: true)
    |> Enum.flat_map(fn pair ->
      case Regex.run(~r/\A(.+)=(\d+)\z/u, String.trim(pair)) do
        [_, k, n] -> [{k, int(n)}]
        _ -> []
      end
    end)
    |> Enum.reject(&is_nil(elem(&1, 1)))
  end

  defp groups(rows) when is_list(rows) do
    Enum.flat_map(rows, fn
      [k, n] -> if int(n), do: [{to_string(k), int(n)}], else: []
      _ -> []
    end)
  end

  defp groups(_), do: []

  defp int(n) when is_integer(n), do: Integer.to_string(n)

  defp int(n) when is_binary(n) do
    case Integer.parse(String.replace(n, ",", "")) do
      {i, ""} -> Integer.to_string(i)
      _ -> nil
    end
  end

  defp int(_), do: nil

  defp map_of(%{} = m), do: m
  defp map_of(_), do: %{}

  defp call_params(content) when is_binary(content) do
    case Jason.decode(content) do
      {:ok, %{} = m} -> field(m, :params) || %{}
      _ -> %{}
    end
  end

  defp call_params(%{} = content), do: field(content, :params) || %{}
  defp call_params(_), do: %{}

  defp field(map, key) when is_map(map) and is_atom(key) do
    case Map.fetch(map, key) do
      {:ok, v} -> v
      :error -> Map.get(map, Atom.to_string(key))
    end
  end

  defp field(_, _), do: nil
end
