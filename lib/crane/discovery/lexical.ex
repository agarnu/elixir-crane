# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Discovery.Lexical do
  @moduledoc """
  Ranks discovery entries against a free-text query. Each entry becomes weighted term counts
  across its name, capabilities, tags, description, and parameter names and descriptions, and
  is scored with a BM25-style formula. Exact matches of the normalized query against an
  entry's name or id, a capability, or a tag add fixed bonuses. Text is lowercased, split on
  non-alphanumeric characters, stemmed with a small suffix list, and stripped of stopwords
  before matching.
  - rank/2 returns scored maps with the entry, score, matched field names, and exact-match
    signals. It keeps only positive scores and sorts by descending score, then name.
  - tokens/1 produces the stemmed, stopword-filtered token list for a string.
  - normalize/1 lowercases a string and collapses runs of non-alphanumeric characters into
    single spaces.
  """

  @k1 1.2
  @b 0.75

  @field_weights %{name: 4.0, capabilities: 4.0, tags: 2.5, description: 1.5, params: 0.6}

  @type scored :: %{entry: map(), score: float(), matched: [atom()], exact: [atom()]}

  @spec rank(String.t(), [map()]) :: [scored()]
  def rank(query, entries) when is_binary(query) and is_list(entries) do
    q_tokens = tokens(query)
    nq = normalize(query)
    docs = Enum.map(entries, &fielded/1)

    n = max(length(docs), 1)

    df =
      Enum.reduce(docs, %{}, fn doc, acc ->
        doc.terms |> Map.keys() |> Enum.reduce(acc, fn t, a -> Map.update(a, t, 1, &(&1 + 1)) end)
      end)

    avg_len = docs |> Enum.map(& &1.length) |> Enum.sum() |> Kernel./(n)

    docs
    |> Enum.map(fn doc ->
      score =
        Enum.reduce(q_tokens, 0.0, fn t, acc ->
          case Map.get(doc.terms, t) do
            nil ->
              acc

            tf ->
              idf = :math.log(1 + (n - Map.get(df, t, 0) + 0.5) / (Map.get(df, t, 0) + 0.5))
              denom = tf + @k1 * (1 - @b + @b * doc.length / max(avg_len, 1.0))
              acc + idf * (tf * (@k1 + 1)) / denom
          end
        end)

      matched =
        doc.fields
        |> Enum.filter(fn {_f, ftoks} -> Enum.any?(q_tokens, &MapSet.member?(ftoks, &1)) end)
        |> Enum.map(&elem(&1, 0))

      exact = exact_signals(nq, doc.entry)

      bonus =
        Enum.reduce(exact, 0.0, fn
          :name, a -> a + 10.0
          :capability, a -> a + 8.0
          :tag, a -> a + 4.0
        end)

      %{entry: doc.entry, score: score + bonus, matched: matched, exact: exact}
    end)
    |> Enum.filter(&(&1.score > 0))
    |> Enum.sort_by(&{-&1.score, &1.entry.name})
  end

  @spec tokens(String.t()) :: [String.t()]
  def tokens(text) when is_binary(text) do
    text
    |> String.downcase()
    |> String.split(~r/[^a-z0-9]+/, trim: true)
    |> Enum.map(&stem/1)
    |> Enum.reject(&(&1 == "" or MapSet.member?(stopwords(), &1)))
  end

  @spec normalize(String.t()) :: String.t()
  def normalize(text) when is_binary(text) do
    text |> String.downcase() |> String.replace(~r/[^a-z0-9]+/, " ") |> String.trim()
  end

  defp fielded(entry) do
    fields = %{
      name: tokens(String.replace(entry.name, ["_", "-"], " ")),
      capabilities: entry.capabilities |> Enum.flat_map(&tokens/1),
      tags: entry.tags |> Enum.flat_map(&tokens/1),
      description: tokens(entry.description),
      params: entry.params |> Enum.flat_map(&tokens("#{&1.name} #{&1.description}"))
    }

    terms =
      Enum.reduce(fields, %{}, fn {field, toks}, acc ->
        w = Map.fetch!(@field_weights, field)
        Enum.reduce(toks, acc, fn t, a -> Map.update(a, t, w, &(&1 + w)) end)
      end)

    %{
      entry: entry,
      terms: terms,
      length: terms |> Map.values() |> Enum.sum(),
      fields: Map.new(fields, fn {f, toks} -> {f, MapSet.new(toks)} end)
    }
  end

  defp exact_signals(nq, entry) do
    name_forms = [normalize(entry.name), normalize(entry.id)]
    caps = Enum.map(entry.capabilities, &normalize/1)
    tags = Enum.map(entry.tags, &normalize/1)

    []
    |> then(&if(nq in name_forms, do: [:name | &1], else: &1))
    |> then(&if(nq in caps, do: [:capability | &1], else: &1))
    |> then(&if(nq in tags, do: [:tag | &1], else: &1))
  end

  @suffixes ~w(ations ation ating ates ated ate ings ing ers er ies ed es s)
  defp stem(word) when byte_size(word) <= 3, do: word

  defp stem(word) do
    stripped =
      Enum.find_value(@suffixes, word, fn suf ->
        if String.ends_with?(word, suf) and byte_size(word) - byte_size(suf) >= 3 do
          base = binary_part(word, 0, byte_size(word) - byte_size(suf))
          if suf == "ies", do: base <> "y", else: base
        end
      end)

    if byte_size(stripped) > 4 and String.ends_with?(stripped, "e"),
      do: binary_part(stripped, 0, byte_size(stripped) - 1),
      else: stripped
  end

  defp stopwords do
    MapSet.new(
      ~w(a an the of to for and or in on with by from at is are be this that it its as into
                  your you me i can could would please do use via one)
    )
  end
end
