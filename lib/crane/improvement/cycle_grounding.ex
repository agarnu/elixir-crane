# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.CycleGrounding do
  @moduledoc """
  Grades the text of an improvement cycle's close against the tool results recorded during
  that cycle. It extracts anchors such as job ids, dates, times, hashes, module names and file
  paths from the text, then checks which of them appear in successful non-action tool output
  or in the goal. It assigns the text a class, reports referenced reads that were not fetched
  or only partly read, and flags claimed actions with no matching successful result. The
  module performs classification and scoping only and makes no writes.
  - classify/5 returns the verdict map with class and the read, given, unbacked, named_unread,
    cut_read and contradicted lists.
  - anchors/2 extracts the identifiers that grading compares against evidence.
  - evidence/2 collects output from successful tool results that are not action tools.
  - claimed_effects/2 lists action tools the text claims to have used without a recorded
    success.
  - scope/6 checks keep or discard verdicts against sub-claim referents and cited evidence.
  """

  @type class :: :grounded | :partly_read | :unbacked | :restated | :bare

  @type verdict :: %{
          class: class(),
          read: [String.t()],
          given: [String.t()],
          unbacked: [String.t()],
          named_unread: [String.t()],
          cut_read: [String.t()]
        }
  @action_tools ~w(notify create_initiative report_gap improvement_topics
                   governance_board soul_sync patch_skill delegate send_media request_mandate
                   escalate chat_read)

  @id_alt ~S'(?:job-\d+(?:-[0-9a-f]{4,})?|task-\d+|topic-\d+(?:-[A-Za-z0-9]+)?|principle-[0-9a-f]{6,}|cerr-[0-9a-f]{6,}|pipe-[a-z_]+-[0-9a-f]{6,}|sc-\d{8}-\d+|[a-z][a-z0-9]*(?:-[a-z0-9]+)*-20\d\d-\d\d-\d\d(?:-[a-z0-9-]+)?)'

  @anchor Regex.compile!(
            ~S'(?<![\w/.-])(' <>
              @id_alt <>
              ~S'|20\d\d-\d\d-\d\d(?:T\d\d:\d\d(?::\d\d)?Z?)?|\b\d\d:\d\d(?::\d\d)?Z?\b|\b[0-9a-f]{7,40}\b|Crane(?:\.[A-Z]\w+)+|[\w./-]+\.(?:exs?|md|json|py)|"[^"\n]{12,}")(?![\w-])'
          )

  @bare_date ~r/\A20\d\d-\d\d-\d\d\z/

  @spec classify(String.t() | nil, [String.t()], String.t() | nil, String.t() | nil, keyword()) ::
          verdict()
  def classify(text, evidence, goal, own_job_id \\ nil, opts \\ []) do
    evid = Enum.map_join(evidence, " ", &norm/1)
    goal = norm(goal)
    anchors = anchors(text, own_job_id)

    read = Enum.filter(anchors, &String.contains?(evid, &1))
    rest = anchors -- read
    given = Enum.filter(rest, &(goal != "" and String.contains?(goal, &1)))
    unbacked = rest -- given

    class =
      cond do
        Enum.any?(read, &strong?/1) -> :grounded
        unbacked != [] -> :unbacked
        given != [] -> :restated
        true -> :bare
      end

    {not_fetched, cut} =
      case Keyword.get(opts, :reads) do
        reads when is_map(reads) and class == :grounded -> overreach(text, reads, own_job_id)
        _ -> {[], []}
      end

    class = if not_fetched != [] or cut != [], do: :partly_read, else: class

    contradicted =
      case Keyword.get(opts, :records) do
        records when is_map(records) ->
          Crane.Jobs.RecordContradiction.check(text, records, own_job_id) ++
            Crane.Jobs.RequestBinding.check(
              text,
              records,
              Keyword.get(opts, :request_turns),
              own_job_id
            )

        _ ->
          []
      end

    class = if contradicted != [], do: :contradicted, else: class

    %{
      class: class,
      read: read,
      given: given,
      unbacked: unbacked,
      named_unread: not_fetched,
      cut_read: cut,
      contradicted: contradicted
    }
  end

  @job_named ~r/(?<![\w\/.-])job-\d+(?:-[0-9a-f]{4,})?(?![\w-])/i
  @quoted ~r/"[^"\n]*"|“[^”\n]*”/u
  @not_read_re ~r/\b(?:not|never|n't)\s+(?:\w+\s+){0,2}(?:read|opened|open|fetched|fetch|examined|inspected|paged|followed|reviewed|looked at)\b|\bun-?read\b|\bnot shown\b|\bwithout (?:reading|opening)\b/i
  @cut_ack_re ~r/not shown|did(?: not|n't) (?:page|follow|read the rest|read further|see the rest)|not paged|first page|(?:page|cut) (?:break|limit)|rest of (?:the|its) (?:record|steps)|remaining steps|partial(?:ly)? (?:read|record)|only (?:read|saw) (?:the )?first|\bnot read:?\s+(?:the\s+)?(?:full|rest|remaining|later|final|whole|entire)\b/i
  @steps_noun ~r/\b(?:calls?|called|steps?)\b/i
  @absence_re ~r/\bno\s+(?:[\w'`-]+\s+){0,3}(?:calls?|steps?)\b|\bnone of (?:them|these|those|the [\w-]+)\b|\bonly\b|\b(?:did not|didn't|does not|doesn't|never|not)\s+(?:\w+\s+)?(?:call|called|calls|make|made)\b|\bno other\b/i
  @signals_fact ~r/\bno (?:failed|identical|repeated)(?: consecutive)? calls?\b|\b(?:failed|identical consecutive) calls?:? none\b/i
  defp overreach("Stopped:" <> _, _reads, _own), do: {[], []}

  defp overreach(text, reads, own_job_id) when is_binary(text) do
    own = String.downcase(own_job_id || "")
    sentences = text |> sentences() |> Enum.map(&String.replace(&1, @quoted, ""))

    ids_of = fn s ->
      @job_named
      |> Regex.scan(s)
      |> Enum.map(&String.downcase(hd(&1)))
      |> Enum.reject(&own?(&1, own))
    end

    named = sentences |> Enum.flat_map(ids_of) |> Enum.uniq()

    not_fetched =
      Enum.filter(named, fn id ->
        not Crane.Jobs.ReadCoverage.read?(reads, id) and
          not Enum.any?(
            sentences,
            &(String.contains?(String.downcase(&1), id) and Regex.match?(@not_read_re, &1))
          )
      end)

    cut =
      if Regex.match?(@cut_ack_re, text) do
        []
      else
        sentences
        |> Enum.reduce({[], []}, fn s, {prev, acc} ->
          ids = ids_of.(s)
          about = if ids != [], do: ids, else: prev
          bare = String.replace(s, @signals_fact, "")

          acc =
            if Regex.match?(@steps_noun, bare) and Regex.match?(@absence_re, bare),
              do:
                acc ++
                  Enum.filter(about, &(Crane.Jobs.ReadCoverage.lookup(reads, &1) == :partial)),
              else: acc

          {if(ids != [], do: ids, else: prev), acc}
        end)
        |> elem(1)
        |> Enum.uniq()
      end

    {Enum.sort(not_fetched), Enum.sort(cut)}
  end

  defp overreach(_, _, _), do: {[], []}

  defp own?(id, own), do: own != "" and (id == own or String.starts_with?(own, id))
  defp sentences(text), do: String.split(text, ~r/(?<=[.!?])\s+|\n+/, trim: true)

  @spec anchors(String.t() | nil, String.t() | nil) :: [String.t()]
  def anchors(nil, _), do: []

  def anchors(text, own_job_id) when is_binary(text) do
    own = String.downcase(own_job_id || "")

    @anchor
    |> Regex.scan(text)
    |> Enum.map(fn [_, a | _] -> a |> String.trim("\"") |> String.downcase() end)
    |> Enum.reject(fn a ->
      String.length(a) < 5 or Regex.match?(~r/\A\d{7,}\z/, a) or
        (own != "" and (a == own or String.starts_with?(own, a)))
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  @spec evidence([map()], String.t() | nil) :: [String.t()]
  def evidence(events, _own_job_id \\ nil) do
    events
    |> Enum.filter(&(type(&1) == "tool_result"))
    |> Enum.map(&payload/1)
    |> Enum.filter(fn p ->
      get(p, :ok) == true and to_string(get(p, :tool)) not in @action_tools
    end)
    |> Enum.map(&value_text(get(&1, :value)))
    |> Enum.reject(&miss?/1)
  end

  @claims [
    {"create_initiative",
     ~r/create_initiative|created (?:an? )?(?:new )?initiative|initiative:\s*'/i},
    {"notify",
     ~r/\bnotif(?:y|ied|ication)\b|escalat(?:ion|ed)\s+(?:sent|to|filed)|\bnotified\b/i},
    {"report_gap", ~r/report_gap|gap report|reported (?:a |the )?gap|filed (?:a |the )?gap/i}
  ]

  @spec claimed_effects(String.t() | nil, [map()]) :: [String.t()]
  def claimed_effects(nil, _), do: []

  def claimed_effects(text, events) when is_binary(text) do
    recorded =
      events
      |> Enum.filter(&(type(&1) == "tool_result"))
      |> Enum.map(&payload/1)
      |> Enum.filter(&(get(&1, :ok) == true))
      |> Enum.map(&to_string(get(&1, :tool)))
      |> MapSet.new()

    for {tool, re} <- @claims, Regex.match?(re, text), tool not in recorded, do: tool
  end

  @type scope_reason :: :referents_unread | :uncited

  @type scoped :: %{
          resolving: [{String.t(), String.t()}],
          out_of_scope: [%{id: String.t(), verdict: String.t(), reason: scope_reason()}]
        }

  @ref_id Regex.compile!(
            ~S'\A(?:' <> @id_alt <> ~S'|Crane(?:\.[A-Z]\w+)+|[\w./-]+\.(?:exs?|md|json|py))\z',
            "i"
          )

  @verdict_re ~r/VERDICT\s+(\S+?):\s*(KEEP|DISCARD|GENUINELY_OPEN)/i

  @spec scope(
          [{String.t(), String.t()}],
          String.t() | nil,
          String.t() | nil,
          [String.t()],
          String.t() | nil,
          %{String.t() => [String.t()]}
        ) :: scoped()
  def scope(verdicts, close_text, goal, evidence, own_job_id \\ nil, known \\ %{}) do
    evid = Enum.map_join(evidence, " ", &norm/1)
    refs = Map.merge(claim_referents(goal), known)
    segs = verdict_segments(close_text)

    {resolving, out} =
      Enum.reduce(verdicts, {[], []}, fn
        {id, v} = verdict, {res, out} when v in ["keep", "discard"] ->
          claim_refs = Map.get(refs, id, [])
          covered = Enum.filter(claim_refs, &String.contains?(evid, &1))

          cited =
            segs
            |> Map.get(id, "")
            |> anchors(own_job_id)
            |> Enum.filter(&(strong?(&1) and String.contains?(evid, &1)))

          cond do
            claim_refs != [] and covered == [] ->
              {res, [%{id: id, verdict: v, reason: :referents_unread} | out]}

            claim_refs == [] and cited == [] ->
              {res, [%{id: id, verdict: v, reason: :uncited} | out]}

            true ->
              {[verdict | res], out}
          end

        verdict, {res, out} ->
          {[verdict | res], out}
      end)

    %{resolving: Enum.reverse(resolving), out_of_scope: Enum.reverse(out)}
  end

  @spec claim_referents(String.t() | nil) :: %{String.t() => [String.t()]}
  def claim_referents(nil), do: %{}

  def claim_referents(goal) when is_binary(goal) do
    case String.split(goal, "Sub-claims:", parts: 2) do
      [_, block] ->
        block
        |> String.split("\n")
        |> claim_lines([])
        |> Map.new(fn {id, text} -> {id, referents_in(text)} end)

      _ ->
        %{}
    end
  end

  @spec referents_in(String.t() | nil) :: [String.t()]
  def referents_in(nil), do: []

  def referents_in(text) when is_binary(text),
    do: text |> anchors(nil) |> Enum.filter(&Regex.match?(@ref_id, &1))

  @claim_line ~r/\A-\s+(\S+?):\s+\w+(?:\s+—\s+(.*))?\z/u

  defp claim_lines([], acc), do: Enum.reverse(acc)

  defp claim_lines([line | rest], acc) do
    case Regex.run(@claim_line, String.trim(line)) do
      [_, id] -> claim_lines(rest, [{id, ""} | acc])
      [_, id, text] -> claim_lines(rest, [{id, text} | acc])
      nil -> claim_lines_other(line, rest, acc)
    end
  end

  defp claim_lines_other(line, rest, [{id, text} | more] = acc) do
    cond do
      String.starts_with?(line, "  ") ->
        claim_lines(rest, [{id, text <> " " <> String.trim(line)} | more])

      String.trim(line) == "" ->
        Enum.reverse(acc)

      true ->
        claim_lines(rest, acc)
    end
  end

  defp claim_lines_other(_line, rest, []), do: claim_lines(rest, [])

  @spec verdict_segments(String.t() | nil) :: %{String.t() => String.t()}
  def verdict_segments(nil), do: %{}

  def verdict_segments(text) when is_binary(text) do
    starts =
      @verdict_re
      |> Regex.scan(text, return: :index)
      |> Enum.map(fn [{s, _}, {is, il} | _] -> {s, binary_part(text, is, il)} end)

    starts
    |> Enum.zip(Enum.drop(starts, 1) ++ [{byte_size(text), nil}])
    |> Enum.reduce(%{}, fn {{s, id}, {e, _}}, acc ->
      Map.put_new(acc, id, binary_part(text, s, e - s))
    end)
  end

  defp strong?(anchor), do: not Regex.match?(@bare_date, anchor)

  defp norm(nil), do: ""

  defp norm(s) when is_binary(s),
    do: s |> String.downcase() |> String.replace(~r/\s+/, " ")

  defp norm(other), do: other |> inspect(limit: :infinity, printable_limit: :infinity) |> norm()

  defp value_text(v) when is_binary(v), do: v
  defp value_text(v), do: inspect(v, limit: :infinity, printable_limit: :infinity)

  defp miss?(text) do
    head = text |> String.slice(0, 160) |> String.downcase()
    String.contains?(head, "found: false") or String.contains?(head, "\"found\": false")
  end

  defp type(%{type: t}), do: t
  defp type(%{"type" => t}), do: t
  defp type(_), do: nil

  defp payload(%{payload: p}) when is_map(p), do: p
  defp payload(%{"payload" => p}) when is_map(p), do: p
  defp payload(%{data: p}) when is_map(p), do: p
  defp payload(_), do: %{}

  defp get(map, key) when is_atom(key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
