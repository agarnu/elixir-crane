# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.MemoryContradiction.Records do
  @moduledoc """
  Selects and renders the records used to check stored principles for contradictions. A
  candidate is matched to stored principles by TF-IDF cosine similarity over request and
  report text, and by tools that a report describes as unavailable while an earlier completed
  record ran them. A nomination requires a report or a blocked, partial, or contradicted
  outcome on either side. Record text is capped by a character budget, keeping the passages
  that share the most vocabulary with the partner record.
  - nominate/3 and nominate_with_meta/3 return the principles to compare with a candidate.
  - denied_tools/3 lists known tools a report marks as not usable.
  - record_text/3 formats one record with its request, report, and lesson.
  """

  alias Crane.Discovery.Lexical
  alias Crane.TrajectoryExtractor

  @untracked_tools ~w(done find_capability __llm__)
  @claimed_completion ~w(success unverified unverifiable)
  @negative ~r/\b(not (?:permitted|allowed|available|reachable|accessible|enabled|registered|found|exposed|possible|supported)|cannot|can't|could not|couldn't|unable|unavailable|no access|does not exist|doesn't exist|no such|impossible|denied|forbidden|without a mandate|is not|isn't|lacks?|missing)\b/i
  @claim_window 160
  @passage_max 800

  def subject_k, do: Application.get_env(:crane, :reflexion_contradiction_subject_k, 3)
  def subject_floor, do: Application.get_env(:crane, :reflexion_contradiction_subject_floor, 0.15)
  def claim_k, do: Application.get_env(:crane, :reflexion_contradiction_claim_k, 2)
  def record_chars, do: Application.get_env(:crane, :reflexion_contradiction_record_chars, 6_000)

  @spec nominate(map(), [map()], map()) :: [{map(), :subject | :claim, float()}]
  def nominate(cand, store, sources), do: cand |> nominate_with_meta(store, sources) |> elem(0)

  @spec nominate_with_meta(map(), [map()], map()) ::
          {[{map(), :subject | :claim, float()}], map()}
  def nominate_with_meta(_cand, [], _sources), do: {[], %{above_floor: 0, denied_tools: []}}

  def nominate_with_meta(cand, store, sources) do
    docs = Map.new([cand | store], &{&1["principle_id"], subject_tokens(&1, sources)})
    idf = idf(Map.values(docs))
    cvec = tfidf(docs[cand["principle_id"]], idf)

    scored =
      store
      |> Enum.map(&{&1, cosine(cvec, tfidf(docs[&1["principle_id"]], idf))})
      |> Enum.sort_by(fn {_, s} -> -s end)

    by_subject =
      scored
      |> Enum.take(subject_k())
      |> Enum.filter(fn {_, s} -> s >= subject_floor() end)
      |> Enum.map(fn {p, s} -> {p, :subject, Float.round(s, 3)} end)

    score_of = Map.new(scored, fn {p, s} -> {p["principle_id"], Float.round(s, 3)} end)
    {evidence, denied} = claim_evidence(cand, store, sources)
    by_claim = Enum.map(evidence, &{&1, :claim, score_of[&1["principle_id"]] || 0.0})

    nominated =
      (by_subject ++ by_claim)
      |> Enum.uniq_by(fn {p, _, _} -> p["principle_id"] end)
      |> Enum.filter(fn {p, _, _} -> has_report?(cand, sources) or has_report?(p, sources) end)

    {nominated,
     %{
       above_floor: Enum.count(scored, fn {_, s} -> s >= subject_floor() end),
       denied_tools: denied
     }}
  end

  @spec denied_tools(map(), map(), MapSet.t()) :: [String.t()]
  def denied_tools(p, sources, known) do
    report = report(p, sources) || ""
    ran = MapSet.new(p["tools"] || [])

    Regex.scan(~r/[a-z][a-z0-9_]+/, report, return: :index)
    |> Enum.flat_map(fn [{at, len}] ->
      t = binary_part(report, at, len)

      if MapSet.member?(known, t) and not MapSet.member?(ran, t) and
           Regex.match?(@negative, window(report, at, len)),
         do: [t],
         else: []
    end)
    |> Enum.uniq()
  end

  defp window(text, at, len) do
    from = max(at - @claim_window, 0)
    binary_part(text, from, min(byte_size(text) - from, at - from + len + @claim_window))
  end

  defp claim_evidence(cand, store, sources) do
    known =
      [cand | store]
      |> Enum.flat_map(&(&1["tools"] || []))
      |> Enum.reject(&(&1 in @untracked_tools))
      |> MapSet.new()

    chan = cand["channel"]
    denied = denied_tools(cand, sources, known)

    evidence =
      denied
      |> Enum.flat_map(fn t ->
        store
        |> Enum.filter(&(t in (&1["tools"] || []) and &1["outcome"] in @claimed_completion))
        |> Enum.max_by(
          &{is_binary(chan) and &1["channel"] == chan, &1["extracted_at"] || ""},
          fn -> nil end
        )
        |> List.wrap()
      end)
      |> Enum.uniq_by(& &1["principle_id"])
      |> Enum.take(claim_k())

    {evidence, denied}
  end

  @doc false
  def request(p, sources), do: get_in(sources, [p["principle_id"], "request"])

  @doc false
  def report(p, sources), do: get_in(sources, [p["principle_id"], "report"])
  @quote_leads ["reporting it could not complete: '", "the actor reported: '"]

  defp has_report?(p, sources),
    do:
      is_binary(report(p, sources)) or p["outcome"] in ~w(blocked partial contradicted) or
        String.contains?(to_string(p["principle"]), @quote_leads)

  defp subject(p, sources) do
    req = request(p, sources) || TrajectoryExtractor.goal_snippet(p) || ""

    case report(p, sources) do
      r when is_binary(r) -> req <> "\n" <> r
      nil -> if(request(p, sources), do: req, else: p["principle"] || req)
    end
  end

  defp subject_tokens(p, sources), do: p |> subject(sources) |> Lexical.tokens()

  defp idf(token_lists) do
    n = length(token_lists)

    token_lists
    |> Enum.flat_map(&Enum.uniq/1)
    |> Enum.frequencies()
    |> Map.new(fn {t, df} -> {t, :math.log((n + 1) / df)} end)
  end

  defp tfidf(tokens, idf) do
    v =
      tokens
      |> Enum.frequencies()
      |> Enum.flat_map(fn {t, tf} ->
        w = (1 + :math.log(tf)) * Map.get(idf, t, 0.0)
        if w > 0, do: [{t, w}], else: []
      end)
      |> Map.new()

    norm = v |> Map.values() |> Enum.map(&(&1 * &1)) |> Enum.sum() |> :math.sqrt()
    if norm == 0, do: %{}, else: Map.new(v, fn {t, w} -> {t, w / norm} end)
  end

  defp cosine(a, b) when map_size(a) > map_size(b), do: cosine(b, a)
  defp cosine(a, b), do: Enum.reduce(a, 0.0, fn {t, w}, acc -> acc + w * Map.get(b, t, 0.0) end)

  @spec record_text(map(), map(), map()) :: {String.t(), boolean()}
  def record_text(p, partner, sources) do
    req = request(p, sources)
    rep = report(p, sources)
    budget = record_chars()

    {req_txt, rep_txt, selected?} =
      if String.length(req || "") + String.length(rep || "") <= budget do
        {req, rep, false}
      else
        partner_stems = partner |> subject(sources) |> Lexical.tokens() |> MapSet.new()
        {r1, r2} = select(req || "", rep || "", partner_stems, budget)
        {r1, r2, true}
      end

    tools = p["tools"] |> List.wrap() |> Enum.join(" -> ")
    chan = if is_binary(p["channel"]), do: " on channel #{p["channel"]}", else: ""
    date = p["extracted_at"] |> to_string() |> String.slice(0, 10)

    text =
      "Job #{p["source_job"] || "?"}, recorded #{date}#{chan}. How it ended: #{p["outcome"] || "?"}. " <>
        "Tools it ran: #{if tools == "", do: "(none recorded)", else: tools}.\n" <>
        "What it was asked:\n#{req_txt || "(not on record)"}\n" <>
        "Its own final report:\n#{rep_txt || "(none on record)"}\n" <>
        "The lesson stored from it:\n#{p["principle"]}"

    {text, selected?}
  end

  defp select(req, rep, partner_stems, budget) do
    parts = Enum.map(passages(req), &{:req, &1}) ++ Enum.map(passages(rep), &{:rep, &1})
    indexed = Enum.with_index(parts)

    firsts =
      [:req, :rep]
      |> Enum.flat_map(fn k ->
        indexed |> Enum.find(fn {{kk, _}, _} -> kk == k end) |> List.wrap()
      end)
      |> Enum.map(&elem(&1, 1))

    ranked =
      indexed
      |> Enum.reject(fn {_, i} -> i in firsts end)
      |> Enum.sort_by(fn {{_, t}, i} -> {-overlap(t, partner_stems), i} end)
      |> Enum.map(&elem(&1, 1))

    used =
      Enum.reduce(firsts, 0, fn i, acc -> acc + String.length(elem(Enum.at(parts, i), 1)) end)

    {keep, _} =
      Enum.reduce(ranked, {MapSet.new(firsts), used}, fn i, {k, u} ->
        n = String.length(elem(Enum.at(parts, i), 1))
        if u + n <= budget, do: {MapSet.put(k, i), u + n}, else: {k, u}
      end)

    {render(indexed, keep, :req), render(indexed, keep, :rep)}
  end

  defp render(indexed, keep, kind) do
    indexed
    |> Enum.filter(fn {{k, _}, _} -> k == kind end)
    |> Enum.chunk_by(fn {_, i} -> MapSet.member?(keep, i) end)
    |> Enum.map(fn [{_, i} | _] = run ->
      text = Enum.map_join(run, "\n", fn {{_, t}, _} -> t end)

      if MapSet.member?(keep, i),
        do: text,
        else:
          "[… #{String.length(text)} characters left out here: the passages that share least with the other record]"
    end)
    |> Enum.join("\n")
    |> case do
      "" -> nil
      t -> t
    end
  end

  defp overlap(text, stems) do
    t = text |> Lexical.tokens() |> MapSet.new()
    MapSet.size(MapSet.intersection(t, stems)) / :math.sqrt(MapSet.size(t) + 1)
  end

  @doc false
  def passages(text) do
    text
    |> String.split(~r/\n+/, trim: true)
    |> Enum.flat_map(fn line ->
      if String.length(line) <= @passage_max,
        do: [line],
        else: line |> String.split(~r/(?<=[.!?])\s+/, trim: true) |> Enum.flat_map(&pieces/1)
    end)
  end

  defp pieces(s) do
    if String.length(s) <= @passage_max,
      do: [s],
      else: s |> String.graphemes() |> Enum.chunk_every(@passage_max) |> Enum.map(&Enum.join/1)
  end
end
