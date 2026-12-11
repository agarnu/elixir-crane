# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Needs.GapName do
  @moduledoc """
  Normalizes free-form capability names into canonical gap keys and groups related ones. Input
  is case-folded, separators are unified, configured phrase substitutions are applied, stop
  and qualifier words are dropped, lemmas are mapped, and plural endings are stripped before
  the remaining tokens are sorted and deduplicated. Two keys are related when one token set
  contains the other with at most one extra token, and a single generic token does not match
  on its own. Clustering joins related keys with a union-find pass.
  - key/1 returns the canonical hyphenated key for a capability string
  - tokens/1 returns the normalized, sorted token list
  - related?/2 tests whether two capability names match
  - cluster/1 groups capability names into sets of related keys
  - Configuration keys: :gap_name_phrases, :gap_name_drop, :gap_name_generic
  """
  @phrases [{"eventstore", "event-store"}, {"colour", "color"}]

  @stop ~w(a an the of for to and with me my i make please some any own add new available)
  @qualifiers ~w(usage optimization optimisation optimize optimise improve management manage handling
             handle support behavior behaviour capability specialist tool copy)
  @lemma %{
    "generation" => "generate",
    "generating" => "generate",
    "inverted" => "invert",
    "inversion" => "invert",
    "inverting" => "invert",
    "ranking" => "rank",
    "scoring" => "score",
    "captioning" => "caption",
    "masked" => "mask",
    "checking" => "check",
    "searching" => "search"
  }
  @generic ~w(image photo picture actor tool model data file text generate list read run mask check
              search research memory telegram context)

  @spec key(String.t()) :: String.t()
  def key(capability) when is_binary(capability), do: capability |> tokens() |> Enum.join("-")
  def key(_), do: ""

  @spec tokens(String.t()) :: [String.t()]
  def tokens(capability) when is_binary(capability) do
    folded = fold(capability)
    raw = String.split(folded, "-", trim: true)

    case raw |> Enum.flat_map(&token/1) |> Enum.uniq() |> Enum.sort() do
      [] -> raw |> Enum.uniq() |> Enum.sort()
      toks -> toks
    end
  end

  def tokens(_), do: []

  @spec related?(String.t(), String.t()) :: boolean()
  def related?(a, b) when is_binary(a) and is_binary(b) do
    ta = MapSet.new(split_key(a))
    tb = MapSet.new(split_key(b))

    cond do
      MapSet.size(ta) == 0 or MapSet.size(tb) == 0 ->
        false

      MapSet.equal?(ta, tb) ->
        true

      true ->
        {small, big} = if MapSet.size(ta) <= MapSet.size(tb), do: {ta, tb}, else: {tb, ta}

        Enum.all?(small, &MapSet.member?(big, &1)) and MapSet.size(big) - MapSet.size(small) <= 1 and
          (MapSet.size(small) >= 2 or not lone_generic?(small))
    end
  end

  def related?(_, _), do: false

  @spec cluster([String.t()]) :: [[String.t()]]
  def cluster(keys) when is_list(keys) do
    keys = keys |> Enum.map(&key_form/1) |> Enum.reject(&(&1 == "")) |> Enum.uniq()
    parent = Map.new(keys, &{&1, &1})

    parent =
      for {a, i} <- Enum.with_index(keys),
          {b, j} <- Enum.with_index(keys),
          i < j,
          related?(a, b),
          reduce: parent do
        acc -> union(acc, a, b)
      end

    keys
    |> Enum.group_by(&find(parent, &1))
    |> Map.values()
    |> Enum.map(&Enum.sort/1)
    |> Enum.sort()
  end

  defp key_form(s), do: key(s)

  defp split_key(s), do: tokens(s)

  defp lone_generic?(set) do
    [only] = MapSet.to_list(set)
    only in generic()
  end

  defp fold(s) do
    folded =
      s
      |> String.downcase()
      |> String.replace(~r/[\s_.:\/]+/, "-")
      |> String.replace(~r/-+/, "-")
      |> String.trim("-")

    Enum.reduce(phrases(), folded, fn {re, to}, acc -> String.replace(acc, re, to) end)
  end

  defp token(t) do
    cond do
      t in stop() ->
        []

      true ->
        t = Map.get(@lemma, t, t) |> stem()
        t = Map.get(@lemma, t, t)
        if t in drop(), do: [], else: [t]
    end
  end

  defp stem(t) do
    cond do
      String.length(t) > 4 and String.ends_with?(t, "ies") ->
        String.slice(t, 0..-4//1) <> "y"

      String.length(t) > 3 and String.ends_with?(t, "s") and not String.ends_with?(t, "ss") ->
        String.slice(t, 0..-2//1)

      true ->
        t
    end
  end

  defp find(parent, x) do
    case Map.fetch!(parent, x) do
      ^x -> x
      p -> find(parent, p)
    end
  end

  defp union(parent, a, b) do
    ra = find(parent, a)
    rb = find(parent, b)
    if ra == rb, do: parent, else: Map.put(parent, ra, rb)
  end

  defp phrases do
    case :persistent_term.get({__MODULE__, :phrases}, nil) do
      nil ->
        compiled =
          (Application.get_env(:crane, :gap_name_phrases, []) ++ @phrases)
          |> Enum.map(fn
            {"colour", to} ->
              {~r/\bcolour/, to}

            {from, to} when is_binary(from) ->
              {Regex.compile!("\\b" <> Regex.escape(from) <> "\\b"), to}

            {%Regex{} = re, to} ->
              {re, to}
          end)

        :persistent_term.put({__MODULE__, :phrases}, compiled)
        compiled

      compiled ->
        compiled
    end
  end

  defp stop, do: @stop
  defp drop, do: @qualifiers ++ Application.get_env(:crane, :gap_name_drop, [])
  defp generic, do: @generic ++ Application.get_env(:crane, :gap_name_generic, [])
end
