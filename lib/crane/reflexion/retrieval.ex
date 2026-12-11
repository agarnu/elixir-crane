# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Reflexion.Retrieval do
  @moduledoc """
  Selects the reflexion principles most relevant to a goal. The goal is normalized, then
  eligible principles are ranked by fusing lexical overlap, semantic similarity from the
  discovery index, and matches for the requesting actor. Each fused score is scaled by a
  credibility factor, and principles with repeated use that score clearly below the corpus
  baseline are dropped. Principles whose tools are denied on the requesting channel are
  filtered out, and retrieval returns nothing until the corpus reaches the warmup threshold.
  - retrieve/2 returns ranked principles with a diagnostics map
  - eligible?/1 rejects retracted, empty, artifact, and toolless principles
  - entries/1 converts principles into discovery index entries
  - chunk_texts/0 returns unique eligible principle texts
  - relevance_floor/0 returns the configured semantic floor
  """

  alias Crane.Discovery.{Index, Lexical}
  alias Crane.Retrieval.Fusion
  alias Crane.TrajectoryExtractor
  @default_floor 0.65
  @default_limit 5
  @min_lexical_overlap 2
  @min_uses_for_exclusion 3
  @exclusion_margin 0.10

  @artifact ~r/^Job \S+ completed with tools:/
  @toolless_success ~r/the sequence done leads to success$/
  @toolless_failure ~r/^When encountering .* the tools\s+may be unreliable/

  @type retrieved :: %{
          principle: String.t(),
          principle_id: String.t() | nil,
          source_job: String.t() | nil,
          outcome: String.t() | nil,
          extracted_at: String.t() | nil,
          tags: String.t(),
          similarity: float() | nil,
          lexical: float() | nil,
          fused: float()
        }

  @spec retrieve(String.t(), keyword()) :: {[retrieved()], map()}
  def retrieve(goal, opts \\ []) when is_binary(goal) do
    goal = goal |> Crane.Channels.Intake.original_message() |> Crane.Literal.operative()
    query_chars = String.length(goal)
    limit = Keyword.get(opts, :limit, config(:reflexion_retrieval_limit, @default_limit))
    all = Keyword.get(opts, :principles) || TrajectoryExtractor.list_all()

    if length(all) < TrajectoryExtractor.warmup_threshold() do
      {[],
       %{
         semantic: false,
         coverage: {0, 0},
         eligible: 0,
         candidates: 0,
         warmup: true,
         query_chars: query_chars
       }}
    else
      channel = Keyword.get(opts, :channel)
      actor_id = Keyword.get(opts, :actor_id)
      scope = Keyword.get(opts, :scope)
      eligible_any = Enum.filter(all, &eligible?/1)

      eligible_all =
        if config(:reflexion_scope_filter, true),
          do: Enum.filter(eligible_any, &Crane.Context.Provenance.offerable?(&1, scope)),
          else: eligible_any

      probe_dropped = length(eligible_any) - length(eligible_all)
      eligible = Enum.reject(eligible_all, &unreachable_on?(&1, channel))
      unreachable_dropped = length(eligible_all) - length(eligible)
      entries = entries(eligible)
      by_name = Map.new(entries, &{&1.name, &1})

      {semantic?, scores, coverage} =
        case Index.score(goal, entries, Keyword.take(opts, [:embed_query])) do
          {:ok, %{scores: s, covered: c, total: t}} when c > 0 -> {true, s, {c, t}}
          {:ok, %{covered: c, total: t}} -> {false, %{}, {c, t}}
          {:unavailable, _} -> {false, %{}, {0, length(entries)}}
        end

      lexical = Lexical.rank(goal, entries)
      lexical_by_name = Map.new(lexical, &{&1.entry.name, &1})

      candidate_names =
        if semantic? do
          floor = config(:reflexion_relevance_floor, @default_floor)
          scores |> Enum.filter(fn {_n, s} -> s >= floor end) |> Enum.map(&elem(&1, 0))
        else
          q_stems = goal |> Lexical.tokens() |> MapSet.new()

          lexical
          |> Enum.filter(fn s ->
            stem_overlap(q_stems, s.entry.description) >= @min_lexical_overlap
          end)
          |> Enum.map(& &1.entry.name)
        end

      candidates = MapSet.new(candidate_names)
      recency = fn name -> -extracted_at_rank(Map.fetch!(by_name, name).principle) end

      semantic_ranked =
        scores
        |> Enum.filter(fn {n, _} -> MapSet.member?(candidates, n) end)
        |> Enum.sort_by(fn {n, s} -> {-s, recency.(n)} end)
        |> Enum.map(&elem(&1, 0))

      lexical_ranked =
        lexical
        |> Enum.filter(&MapSet.member?(candidates, &1.entry.name))
        |> Enum.sort_by(fn s -> {-s.score, recency.(s.entry.name)} end)
        |> Enum.map(& &1.entry.name)

      baseline = TrajectoryExtractor.corpus_baseline(all)
      tags = Keyword.get_lazy(opts, :lesson_tags, &Crane.Reflexion.LessonTags.all_active/0)

      own_ranked =
        if is_binary(actor_id) and actor_id != "" do
          entries
          |> Enum.filter(fn e ->
            MapSet.member?(candidates, e.name) and principle_actor(e.principle) == actor_id
          end)
          |> Enum.sort_by(fn e -> recency.(e.name) end)
          |> Enum.map(& &1.name)
        else
          []
        end

      ranked =
        Fusion.rrf_ranked(
          [lexical_ranked, semantic_ranked] ++ if(own_ranked == [], do: [], else: [own_ranked])
        )
        |> Enum.map(fn {name, fscore} ->
          entry = Map.fetch!(by_name, name)
          {entry, fscore * credibility_factor(entry.principle, baseline)}
        end)
        |> Enum.reject(fn {entry, _} -> demonstrably_unhelpful?(entry.principle, baseline) end)
        |> Enum.sort_by(fn {entry, score} -> {-score, -extracted_at_rank(entry.principle)} end)
        |> Enum.take(limit)
        |> Enum.map(fn {entry, score} ->
          lex = Map.get(lexical_by_name, entry.name)

          %{
            principle: entry.description,
            principle_id: Map.get(entry.principle, "principle_id"),
            source_job: Map.get(entry.principle, "source_job"),
            outcome: Map.get(entry.principle, "outcome"),
            extracted_at: Map.get(entry.principle, "extracted_at"),
            tags:
              tags
              |> Map.get(Map.get(entry.principle, "principle_id"), [])
              |> Crane.Reflexion.LessonTags.render(),
            similarity: scores |> Map.get(entry.name) |> round3(),
            lexical: lex && Float.round(lex.score * 1.0, 3),
            fused: Float.round(score, 5)
          }
        end)

      {ranked,
       %{
         semantic: semantic?,
         coverage: coverage,
         eligible: length(eligible),
         candidates: MapSet.size(candidates),
         unreachable_dropped: unreachable_dropped,
         probe_dropped: probe_dropped,
         own_candidates: length(own_ranked),
         warmup: false,
         query_chars: query_chars
       }}
    end
  end

  @spec eligible?(map()) :: boolean()
  def eligible?(principle) when is_map(principle) do
    text = Map.get(principle, "principle") || Map.get(principle, :principle) || ""
    retracted = Map.get(principle, "retracted_at") || Map.get(principle, :retracted_at)

    is_binary(text) and text != "" and is_nil(retracted) and
      not Regex.match?(@artifact, text) and
      not Regex.match?(@toolless_success, text) and
      not Regex.match?(@toolless_failure, text)
  end

  @spec chunk_texts() :: [String.t()]
  def chunk_texts do
    TrajectoryExtractor.list_all()
    |> Enum.filter(&eligible?/1)
    |> Enum.map(&Map.get(&1, "principle"))
    |> Enum.uniq()
  rescue
    e ->
      Crane.FailSoft.record("retrieval.chunk_texts", e)
      []
  end

  @spec entries([map()]) :: [map()]
  def entries(principles) do
    principles
    |> Enum.with_index()
    |> Enum.map(fn {p, i} ->
      text = Map.get(p, "principle") || ""
      name = Map.get(p, "principle_id") || "row-#{i}"

      %{
        name: name,
        id: name,
        kind: :tool,
        description: text,
        capabilities: [],
        tags: [],
        params: [],
        chunks: [{:principle, text}],
        principle: p
      }
    end)
  end

  def relevance_floor, do: config(:reflexion_relevance_floor, @default_floor)

  @spec unreachable_on?(map(), String.t() | nil) :: boolean()
  def unreachable_on?(_principle, nil), do: false

  def unreachable_on?(principle, channel) when is_binary(channel) do
    tools = Map.get(principle, "tools") || Map.get(principle, :tools) || []

    tools
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 in ["done", "__llm__"]))
    |> Enum.any?(&Crane.Permissions.channel_denied?(channel, &1))
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp principle_actor(principle),
    do: Map.get(principle, "actor_id") || Map.get(principle, :actor_id)

  defp credibility_factor(principle, baseline) when baseline > 0 do
    TrajectoryExtractor.credibility_score(principle, baseline) / baseline
  end

  defp credibility_factor(_principle, _baseline), do: 1.0

  defp demonstrably_unhelpful?(principle, baseline) do
    uses = Map.get(principle, "a3_use_count") || 0

    uses >= @min_uses_for_exclusion and
      TrajectoryExtractor.credibility_score(principle, baseline) < baseline - @exclusion_margin
  end

  defp extracted_at_rank(principle) do
    case Map.get(principle, "extracted_at") do
      at when is_binary(at) ->
        case DateTime.from_iso8601(at) do
          {:ok, dt, _} -> DateTime.to_unix(dt)
          _ -> 0
        end

      _ ->
        0
    end
  end

  defp stem_overlap(q_stems, text) do
    text |> Lexical.tokens() |> MapSet.new() |> MapSet.intersection(q_stems) |> MapSet.size()
  end

  defp round3(nil), do: nil
  defp round3(x), do: Float.round(x * 1.0, 3)

  defp config(key, default), do: Application.get_env(:crane, key, default)
end
