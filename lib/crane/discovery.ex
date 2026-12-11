# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Discovery do
  @moduledoc """
  Discovery resolves a free-text query against a corpus of tools, actors, and optionally
  scripts. It fuses lexical matches with embedding similarity using weighted reciprocal rank
  fusion, then returns either one confident match (exact name, unique capability, or a clear
  similarity lead) or a ranked candidate list. Each candidate carries an availability state
  for the given channel and a fit check against the inputs it needs.
  - resolve/2 returns a confident match, a candidate list, or nothing.
  - list/1 groups tools and actors with their availability.
  - availability/2 classifies an entry as available, denied, mandate, delegate, or inactive.
  - mandate_neighbors/3 finds mandated tools outside the current view that relate to the shown
    ones.
  - works_beside/3 lists available neighboring tools for a given tool.
  Thresholds come from the application config keys discovery_candidate_floor,
  discovery_confident_similarity, discovery_confident_margin, and discovery_lexical_weight.
  """

  alias Crane.Discovery.{Corpus, Index, Lexical}
  alias Crane.Permissions
  alias Crane.Permissions.ChannelPolicy
  alias Crane.Retrieval.Fusion

  @default_confident 0.72
  @default_margin 0.04
  @default_floor 0.55
  @default_limit 5
  @default_lexical_weight 1.0

  @type availability :: :available | :denied | :mandate | :delegate | :inactive
  @type candidate :: %{
          name: String.t(),
          id: String.t(),
          kind: :tool | :actor | :script,
          description: String.t(),
          capabilities: [String.t()],
          status: String.t(),
          availability: availability(),
          similarity: float() | nil,
          lexical: float() | nil,
          matched: [atom()],
          exact: [atom()],
          fused: float(),
          needs: Crane.Discovery.Fit.needs(),
          gives: [String.t()] | nil,
          fit: Crane.Discovery.Fit.verdict()
        }

  @spec resolve(String.t(), keyword()) ::
          {:confident, candidate(), :name | :capability | :semantic, map()}
          | {:candidates, [candidate()], map()}
          | {:nothing, map()}
  def resolve(query, opts \\ []) when is_binary(query) do
    channel = Keyword.get(opts, :channel)
    limit = Keyword.get(opts, :limit, @default_limit)

    entries =
      Keyword.get_lazy(opts, :entries, fn ->
        Corpus.entries() ++
          if Keyword.get(opts, :scripts, false), do: Corpus.script_entries(), else: []
      end)

    ranked_on = Crane.Literal.operative(query)
    lexical = Lexical.rank(ranked_on, entries)

    {semantic?, scores, coverage} =
      case Index.score(ranked_on, entries, Keyword.take(opts, [:embed_query])) do
        {:ok, %{scores: s, covered: c, total: t}} when c > 0 -> {true, s, {c, t}}
        {:ok, %{covered: c, total: t}} -> {false, %{}, {c, t}}
        {:unavailable, _} -> {false, %{}, {0, length(entries)}}
      end

    meta = %{
      semantic: semantic?,
      coverage: coverage,
      searched: %{
        tools: Enum.count(entries, &(&1.kind == :tool)),
        actors: Enum.count(entries, &(&1.kind == :actor))
      },
      query: query,
      literal: Crane.Literal.texts(query)
    }

    by_name = Map.new(entries, &{&1.name, &1})
    floor = config(:discovery_candidate_floor, @default_floor)

    semantic_ranked =
      scores
      |> Enum.filter(fn {_n, s} -> s >= floor end)
      |> Enum.sort_by(fn {n, s} -> {-s, n} end)
      |> Enum.map(&elem(&1, 0))

    lexical_ranked = lexical |> Enum.map(& &1.entry.name) |> Enum.uniq()
    lexical_by_name = lexical |> Enum.reverse() |> Map.new(&{&1.entry.name, &1})

    lexical_weight =
      if semantic?, do: config(:discovery_lexical_weight, @default_lexical_weight), else: 1.0

    {have, fit_mode} =
      case Crane.Discovery.Fit.parse_have(Keyword.get(opts, :have)) do
        nil -> {Keyword.get(opts, :observed), :observed}
        stated -> {stated, :stated}
      end

    ranked = Fusion.rrf_weighted_ranked([{lexical_weight, lexical_ranked}, {1.0, semantic_ranked}])

    fused =
      ranked
      |> promote_named_scripts(by_name, lexical_by_name, limit)
      |> Enum.take(limit)
      |> Enum.map(fn {name, fscore} ->
        entry = Map.fetch!(by_name, name)
        lex = Map.get(lexical_by_name, name)

        %{
          name: entry.name,
          id: entry.id,
          kind: entry.kind,
          description: entry.description,
          capabilities: entry.capabilities,
          status: entry.status,
          availability: availability(entry, channel),
          similarity: scores |> Map.get(name) |> round3(),
          lexical: lex && Float.round(lex.score * 1.0, 3),
          matched: (lex && lex.matched) || [],
          exact: (lex && lex.exact) || [],
          fused: Float.round(fscore, 5),
          needs: Map.get(entry, :needs),
          gives: Map.get(entry, :gives),
          fit: Crane.Discovery.Fit.check(Map.get(entry, :needs), have, fit_mode)
        }
      end)
      |> Crane.Discovery.Fit.demote()

    exact_name = Enum.find(fused, &(:name in &1.exact))
    exact_caps = Enum.filter(fused, &(:capability in &1.exact or :tag in &1.exact))

    semantic_top =
      if semantic?,
        do: semantically_confident(Enum.reject(fused, &match?(%{fit: {:short, _}}, &1)), scores)

    cond do
      fused == [] ->
        {:nothing, meta}

      exact_name != nil ->
        {:confident, exact_name, :name, meta}

      length(exact_caps) == 1 ->
        {:confident, hd(exact_caps), :capability, meta}

      semantic_top != nil ->
        {:confident, semantic_top, :semantic, meta}

      true ->
        {:candidates, fused, meta}
    end
  end

  defp promote_named_scripts(ranked, by_name, lexical_by_name, limit) do
    script? = fn name -> match?(%{kind: :script}, Map.get(by_name, name)) end
    exact? = fn name -> match?(%{exact: [_ | _]}, Map.get(lexical_by_name, name)) end

    {named, rest} = Enum.split_with(ranked, fn {name, _} -> script?.(name) and exact?.(name) end)

    lead =
      lexical_by_name
      |> Map.values()
      |> Enum.max_by(& &1.score, fn -> nil end)

    rest =
      with %{entry: %{name: lead_name}} <- lead,
           true <- script?.(lead_name),
           idx when is_integer(idx) and idx >= limit <-
             Enum.find_index(rest, fn {name, _} -> name == lead_name end) do
        {row, others} = List.pop_at(rest, idx)
        List.insert_at(others, min(2, length(others)), row)
      else
        _ -> rest
      end

    named ++ rest
  rescue
    _ -> ranked
  end

  @spec list(keyword()) :: %{tools: [candidate()], actors: [candidate()]}
  def list(opts \\ []) do
    channel = Keyword.get(opts, :channel)
    entries = Keyword.get(opts, :entries) || Corpus.entries()

    cands =
      Enum.map(entries, fn e ->
        %{
          name: e.name,
          id: e.id,
          kind: e.kind,
          description: e.description,
          capabilities: e.capabilities,
          status: e.status,
          availability: availability(e, channel),
          similarity: nil,
          lexical: nil,
          matched: [],
          exact: [],
          fused: 0.0,
          needs: Map.get(e, :needs),
          gives: Map.get(e, :gives),
          fit: :unknown
        }
      end)

    %{
      tools: Enum.filter(cands, &(&1.kind == :tool)),
      actors: Enum.filter(cands, &(&1.kind == :actor))
    }
  end

  @spec availability(map(), String.t() | nil) :: availability()
  def availability(%{kind: :actor} = entry, _channel) do
    if entry.status in ["active", "idle"], do: :delegate, else: :inactive
  end

  def availability(%{kind: :script}, channel),
    do: availability(%{kind: :tool, name: "run_script"}, channel)

  def availability(%{kind: :tool, name: name}, channel) do
    cond do
      not Permissions.channel_denied?(channel, name) -> :available
      match?(%{mandates: true}, ChannelPolicy.profile(channel)) -> :mandate
      true -> :denied
    end
  end

  @spec mandate_neighbors([String.t()], String.t() | nil, keyword()) :: [
          %{name: String.t(), description: String.t(), of: [String.t()]}
        ]
  def mandate_neighbors(shown, channel, opts \\ []) when is_list(shown) do
    entries = Keyword.get_lazy(opts, :entries, &Corpus.entries/0)

    by_name = Map.new(entries, &{Corpus.tool_name(&1.name), &1})

    anchors = shown |> Enum.map(&Corpus.tool_name/1) |> Enum.uniq()

    in_view = MapSet.new(anchors)

    entries
    |> Enum.filter(&(&1.kind == :tool))
    |> Enum.reject(&MapSet.member?(in_view, Corpus.tool_name(&1.name)))
    |> Enum.filter(&(availability(&1, channel) == :mandate))
    |> Enum.flat_map(fn tool ->
      name = Corpus.tool_name(tool.name)
      own = MapSet.new(neighbors_of(tool))

      of =
        for anchor <- anchors,
            MapSet.member?(own, anchor) or name in neighbors_of(Map.get(by_name, anchor)),
            uniq: true,
            do: anchor

      declared = neighbors_of(tool)
      of = Enum.sort_by(of, fn a -> Enum.find_index(declared, &(&1 == a)) || length(declared) end)

      if of == [], do: [], else: [%{name: tool.name, description: tool.description, of: of}]
    end)
    |> Enum.sort_by(& &1.name)
  end

  @spec first_sentence(String.t() | nil) :: String.t()
  def first_sentence(nil), do: ""

  def first_sentence(text) when is_binary(text) do
    text |> String.split(~r/(?<=[.!?])\s/, parts: 2) |> hd() |> String.trim()
  end

  defp neighbors_of(nil), do: []

  defp neighbors_of(entry),
    do: entry |> Map.get(:neighborhood, []) |> Enum.map(&Corpus.tool_name/1)

  @spec works_beside(String.t(), String.t() | nil, keyword()) :: [String.t()]
  def works_beside(tool, channel, opts \\ []) when is_binary(tool) do
    entries = Keyword.get_lazy(opts, :entries, &Corpus.entries/0)
    name = Corpus.tool_name(tool)

    by_name =
      Enum.reduce(entries, %{}, fn e, acc ->
        acc = Map.put_new(acc, Corpus.tool_name(e.name), e)

        case Map.get(e, :id) do
          id when is_binary(id) -> Map.put_new(acc, Corpus.tool_name(id), e)
          _ -> acc
        end
      end)

    excluded = [name | Crane.ExpertiseDirectoryServer.always_visible()]

    by_name
    |> Map.get(name)
    |> neighbors_of()
    |> Enum.uniq()
    |> Enum.reject(&(&1 in excluded))
    |> Enum.filter(fn n ->
      case Map.get(by_name, n) do
        %{kind: :tool} = e -> availability(e, channel) == :available
        _ -> false
      end
    end)
    |> Enum.take(Keyword.get(opts, :limit, 4))
  end

  def confident_similarity, do: config(:discovery_confident_similarity, @default_confident)

  defp semantically_confident(fused, scores) do
    threshold = confident_similarity()
    margin = config(:discovery_confident_margin, @default_margin)

    ranked =
      fused
      |> Enum.map(&{&1, Map.get(scores, &1.name)})
      |> Enum.reject(fn {_c, s} -> is_nil(s) end)
      |> Enum.sort_by(fn {_c, s} -> -s end)

    case ranked do
      [{top, top_sim} | rest] ->
        runner_up = rest |> Enum.map(&elem(&1, 1)) |> Enum.max(fn -> 0.0 end)
        if top_sim >= threshold and top_sim - runner_up >= margin, do: top

      [] ->
        nil
    end
  end

  defp round3(nil), do: nil
  defp round3(x), do: Float.round(x * 1.0, 3)

  defp config(key, default), do: Application.get_env(:crane, key, default)
end
