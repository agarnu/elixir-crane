# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Jobs.RecordEvidence do
  @moduledoc """
  Builds and checks evidence for claims in a job report. Each successful job_record
  observation in a turn history becomes a unit holding the record's runtime facts for one job.
  Clauses are matched against those facts by tool name, job identifier, step numbers or
  ranges, call counts, and negation, and first-person or promised-action clauses are never
  treated as supported. Failures in these steps are recorded through the fail-soft logger and
  yield no evidence.
  - units/1: turns a list of observations into evidence units.
  - support/3: returns the unit that backs a clause, or nil.
  - referent_fn/2: resolves which job a clause refers to.
  - note_subject/3: lists the jobs that a set of report clauses cite.
  """

  alias Crane.Jobs.Evidence
  alias Crane.Tools.JobRecord

  @enforce_keys [:ref, :step, :job, :facts]
  defstruct [:ref, :step, :job, :facts]

  @type t :: %__MODULE__{ref: String.t(), step: term(), job: String.t(), facts: map()}

  @record_tools ~w(job_record)
  @target_re ~r/\b[a-z][a-z_]*(?:-[a-z][a-z_]*)*-\d[0-9a-z]*(?:-[0-9a-z]+)*\b/i
  @step_pair_re ~r/\b(?:steps?|entries|entry)\s+(\d+)\s*(?:→|->|–|-|to)\s*(\d+)\b|\b(\d+)\s*→\s*(\d+)\b/iu
  @step_one_re ~r/\bstep\s+(\d+)\b(?!\s*(?:→|->|–|-|to)\s*\d)/iu
  @count_re ~r/\b(\d{1,3}|zero|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\s+(?:\w+\s+){0,2}?(?:calls?|decides|decisions|reads|times|total|results)\b/i
  @numbers ~w(zero one two three four five six seven eight nine ten eleven twelve)
           |> Enum.with_index()
           |> Map.new()
  @split_re ~r/(?:,?\s+(?:and|but|while|whereas|yet)\s+|;\s+)/iu
  @pronoun_re ~r/\b(?:it|them|this item|that item|these|those)\b/i
  @first_person_re ~r/\b(?:I|I've|I'm|we|we've|my|our)\b/
  @negation_re ~r/\A(?:no|not|never|none|neither|nor|without|didn't|doesn't|wasn't|weren't|hasn't|haven't)\z/i
  @failed_re ~r/\bfail/i
  @effect_or_promise_re ~r/\b(?:I|we)(?:'ve|\s+have)?\s+(?:just\s+|already\s+|now\s+)?(?:successfully\s+)?(?:generated|rendered|sent|delivered|submitted|queued|uploaded|posted|dispatched|delegated|spawned|created|saved|wrote|written|transmitted|attached|ran|executed|started|stopped|restarted|deployed|installed|enabled|disabled|configured|registered|upgraded|updated|changed|fixed|applied|removed|deleted|notified)\b|\b(?:I|we)(?:'ll|\s+will|'m|\s+am)\b/i

  @spec units([map()] | term()) :: [t()]
  def units(turns) when is_list(turns) do
    for t <- turns,
        t.role == "observation",
        tool_of(t) in @record_tools,
        ok?(t.content),
        facts <- [t.content |> value_of() |> record_of() |> JobRecord.runtime_part()],
        is_map(facts) and is_binary(facts.job) do
      step = step_of(t)

      %__MODULE__{
        ref: "job_record@#{step || "?"} (record of #{facts.job})",
        step: step,
        job: facts.job,
        facts: facts
      }
    end
  rescue
    e ->
      Crane.FailSoft.record("record_evidence.units", e)
      []
  end

  def units(_), do: []

  @spec support(String.t(), [t()], (String.t() -> term())) :: t() | nil
  def support(clause, units, referent)
      when is_binary(clause) and is_list(units) and is_function(referent, 1) do
    ids = referent_ids(referent.(clause))

    if ids == [] or Regex.match?(@first_person_re, clause) or
         Regex.match?(@effect_or_promise_re, clause) do
      nil
    else
      units
      |> Enum.filter(fn u -> Enum.any?(ids, &same_job?(&1, u.job)) end)
      |> Enum.find(&supported?(clause, &1.facts))
    end
  rescue
    _ -> nil
  end

  def support(_, _, _), do: nil

  @spec referent_fn(String.t() | term(), [map()]) :: (String.t() -> term())
  def referent_fn(text, turns) when is_binary(text) and is_list(turns) do
    scope = Crane.Jobs.ReportCheck.attribution_scope(text, turns)
    read = turns |> units() |> Enum.map(& &1.job) |> Enum.uniq()
    own = own_tools(turns)
    sole = if match?([_], read) and not Regex.match?(~r/\bjob-\d+/i, text), do: hd(read)

    fn clause ->
      case Crane.Jobs.ReportCheck.referent_of(clause, scope) do
        nil when is_binary(sole) ->
          words = ~r/[A-Za-z_][A-Za-z0-9_]*/ |> Regex.scan(clause) |> List.flatten()

          if Regex.match?(@first_person_re, clause) or Enum.any?(words, &(&1 in own)),
            do: nil,
            else: {:job, sole}

        r ->
          r
      end
    end
  rescue
    _ -> fn _ -> nil end
  end

  def referent_fn(_, _), do: fn _ -> nil end

  defp own_tools(turns) do
    for t <- turns,
        t.role == "tool_call",
        tool <- [tool_of(t)],
        is_binary(tool),
        tool not in ["done" | @record_tools],
        into: MapSet.new(),
        do: tool
  end

  @spec note_subject([String.t()], String.t() | term(), [map()]) :: [String.t()]
  def note_subject(clauses, text, turns)
      when is_list(clauses) and clauses != [] and is_binary(text) do
    read = turns |> units() |> Enum.map(& &1.job) |> Enum.uniq()
    referent = referent_fn(text, turns)

    whole =
      Crane.Jobs.ReportCheck.system_claim_clauses(text) ++
        String.split(text, ~r/(?<=[.;!?\n])\s+|\n+/, trim: true)

    per_clause =
      Enum.map(clauses, fn c ->
        (Enum.find(whole, &(&1 == c or Crane.Jobs.ReportCheck.clip(String.trim(&1)) == c)) || c)
        |> String.trim()
        |> referent.()
        |> referent_ids()
        |> Enum.flat_map(fn id -> Enum.filter(read, &same_job?(&1, id)) end)
      end)

    if read != [] and Enum.all?(per_clause, &(&1 != [])),
      do: per_clause |> List.flatten() |> Enum.uniq(),
      else: []
  rescue
    e ->
      Crane.FailSoft.record("record_evidence.note_subject", e)
      []
  end

  def note_subject(_, _, _), do: []

  defp supported?(clause, facts) do
    case segments(clause, facts) do
      [] ->
        false

      segs ->
        segs
        |> Enum.reduce_while([], fn seg, inherited ->
          if segment_supported?(seg, facts, inherited) do
            {:cont,
             case targets_in(seg, facts) do
               [] -> inherited
               ts -> ts
             end}
          else
            {:halt, :no}
          end
        end)
        |> Kernel.!=(:no)
    end
  end

  defp segments(clause, facts) do
    @split_re
    |> Regex.split(clause, trim: true)
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.reduce([], fn part, acc ->
      case {acc, tools_named(part, facts)} do
        {[prev | rest], []} -> [prev <> " and " <> part | rest]
        _ -> [part | acc]
      end
    end)
    |> Enum.reverse()
  end

  defp segment_supported?(seg, facts, inherited) do
    with [tool] <- tools_named(seg, facts),
         targets = with_inherited(targets_in(seg, facts), inherited, seg),
         pairs = step_pairs(seg),
         singles = step_singles(seg),
         true <- targets != [] or pairs != [] or singles != [],
         true <- anchors_in_runtime?(seg, tool, targets, pairs, singles, facts) do
      if negated?(seg, tool),
        do: absence?(tool, targets, pairs, singles, seg, facts),
        else: presence?(tool, targets, pairs, singles, seg, facts)
    else
      _ -> false
    end
  end

  defp with_inherited([], inherited, seg),
    do: if(Regex.match?(@pronoun_re, seg), do: inherited, else: [])

  defp with_inherited(targets, _, _), do: targets

  defp presence?(tool, targets, pairs, singles, seg, facts) do
    pool =
      if Regex.match?(@failed_re, seg),
        do: all_targets(facts, tool),
        else: ok_targets(facts, tool)

    lines = Enum.filter(facts.calls, &(&1.tool == tool))

    called?(facts, tool) and Enum.all?(targets, &(&1 in pool)) and
      Enum.all?(pairs, fn {i, j} ->
        case Enum.find(lines, &(&1.i == i and &1.j == j)) do
          nil ->
            false

          line ->
            not match?([_], targets) or line.target == nil or bare(line.target) == hd(targets)
        end
      end) and
      Enum.all?(singles, fn s -> Enum.any?(lines, &(&1.i == s or &1.j == s)) end) and
      Enum.all?(
        counts(seg),
        &(&1 in [
            length(ok_targets(facts, tool)),
            length(all_targets(facts, tool)),
            length(targets),
            Map.get(facts.ok_calls, tool)
          ])
      )
  end

  defp absence?(tool, targets, pairs, singles, seg, facts) do
    pairs == [] and singles == [] and counts(seg) == [] and targets != [] and
      complete?(facts, tool) and
      not Enum.any?(targets, &(&1 in all_targets(facts, tool)))
  end

  defp complete?(facts, tool) do
    calls =
      Map.get(facts.ok_calls, tool, 0) +
        (facts.failed_calls
         |> Enum.filter(fn {k, _} -> tool_part(k) == tool end)
         |> Enum.map(&elem(&1, 1))
         |> Enum.sum())

    not facts.truncated? and facts.ended_done? and not Map.has_key?(facts.more, tool) and
      not MapSet.member?(facts.no_result, tool) and calls == length(all_targets(facts, tool))
  end

  defp called?(facts, tool),
    do:
      Map.has_key?(facts.ok_calls, tool) or
        Enum.any?(Map.keys(facts.failed_calls), &(tool_part(&1) == tool))

  defp ok_targets(facts, tool), do: facts.targets_ok |> Map.get(tool, []) |> Enum.map(&bare/1)

  defp all_targets(facts, tool),
    do:
      ok_targets(facts, tool) ++ (facts.targets_failed |> Map.get(tool, []) |> Enum.map(&bare/1))

  defp bare(t), do: t |> String.split(" ") |> List.last() |> String.downcase()

  defp tool_part(failed_key), do: failed_key |> String.split("/") |> hd()

  defp beside_re(tool) do
    t = Regex.escape(tool)

    ~r/\b#{t}`?\s+(?:calls?|reads?|tool|lookups?|queries|query|requests?)\b|\b(?:called|calling|call|calls|with|via|using|ran)\s+(?:the\s+|a\s+|an\s+)?`?#{t}\b/i
  end

  defp tools_named(seg, facts) do
    known = recorded_tools(facts)

    named =
      ~r/[A-Za-z_][A-Za-z0-9_]*/
      |> Regex.scan(seg)
      |> List.flatten()
      |> Enum.uniq()
      |> Enum.filter(fn tok ->
        tok != "done" and not (tok in @record_tools and tok not in known) and
          (tok in known or registered?(tok)) and
          (String.contains?(tok, "_") or Regex.match?(beside_re(tok), seg))
      end)

    verbs =
      for tool <- Enum.sort(known),
          String.contains?(tool, "_"),
          tool not in named,
          [stem | _] = String.split(tool, "_"),
          String.length(stem) >= 4,
          Regex.match?(verb_re(stem), seg),
          do: tool

    named ++ verbs
  end

  defp verb_re(stem) do
    root = if String.ends_with?(stem, "e"), do: String.slice(stem, 0..-2//1), else: stem
    ~r/\b(?:#{Regex.escape(stem)}(?:s|d)?|#{Regex.escape(root)}(?:es|ed|ing))\b/i
  end

  defp recorded_tools(facts) do
    (Map.keys(facts.ok_calls) ++
       Enum.map(Map.keys(facts.failed_calls), &tool_part/1) ++ Enum.map(facts.calls, & &1.tool))
    |> MapSet.new()
  end

  defp registered?(tok) do
    Crane.ExpertiseDirectoryServer.tool_registered?(tok)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp targets_in(seg, facts) do
    @target_re
    |> Regex.scan(seg)
    |> Enum.map(&(&1 |> hd() |> String.downcase()))
    |> Enum.reject(&same_job?(&1, facts.job))
    |> Enum.uniq()
  end

  defp step_pairs(seg) do
    @step_pair_re
    |> Regex.scan(seg)
    |> Enum.map(fn m ->
      case m do
        [_, i, j] -> {String.to_integer(i), String.to_integer(j)}
        [_, "", "", i, j] -> {String.to_integer(i), String.to_integer(j)}
      end
    end)
  end

  defp step_singles(seg),
    do: @step_one_re |> Regex.scan(seg) |> Enum.map(fn [_, n] -> String.to_integer(n) end)

  defp counts(seg) do
    @count_re
    |> Regex.scan(seg)
    |> Enum.map(fn [_, w | _] ->
      w = String.downcase(w)
      if w =~ ~r/\A\d+\z/, do: String.to_integer(w), else: Map.get(@numbers, w)
    end)
  end

  defp negated?(seg, tool) do
    stem = tool |> String.split("_") |> hd()

    re =
      if String.contains?(tool, "_"),
        do: ~r/\b#{Regex.escape(tool)}\b|#{Regex.source(verb_re(stem))}/i,
        else: ~r/\b#{Regex.escape(tool)}\b/i

    case Regex.run(re, seg, return: :index) do
      [{at, _} | _] ->
        ~r/[\w'’]+/u
        |> Regex.scan(binary_part(seg, 0, at))
        |> List.flatten()
        |> Enum.take(-5)
        |> Enum.any?(
          &(Regex.match?(@negation_re, &1) or
              String.ends_with?(String.downcase(&1), ["n't", "n’t"]))
        )

      _ ->
        false
    end
  end

  defp anchors_in_runtime?(seg, tool, targets, pairs, singles, facts) do
    {subject, attribute} = Evidence.anchors(seg)

    handled =
      targets ++
        Enum.flat_map(pairs, fn {i, j} -> ["#{i}", "#{j}"] end) ++
        Enum.map(singles, &"#{&1}") ++ Enum.map(counts(seg), &"#{&1}")

    text = normalise(facts.text)

    (subject ++ attribute)
    |> Enum.reject(fn a ->
      d = String.downcase(a)

      d == tool or d in handled or Enum.any?(targets, &String.contains?(&1, d)) or
        same_job?(d, facts.job)
    end)
    |> Enum.all?(&Regex.match?(~r/(?<![\w.])#{Regex.escape(normalise(&1))}(?![\w]|\.\w)/u, text))
  end

  defp referent_ids({:job, id}), do: [id]
  defp referent_ids({:jobs, ids}) when is_list(ids), do: ids
  defp referent_ids(_), do: []

  defp same_job?(a, b) when is_binary(a) and is_binary(b) do
    a = String.downcase(a)
    b = String.downcase(b)
    a == b or String.starts_with?(a, b <> "-") or String.starts_with?(b, a <> "-")
  end

  defp same_job?(_, _), do: false

  defp normalise(text), do: text |> String.replace(~r/\s+/u, " ") |> String.downcase()

  defp record_of(%{record: r}), do: r
  defp record_of(%{"record" => r}), do: r
  defp record_of(_), do: nil

  defp value_of(%{value: v}), do: v
  defp value_of(%{"value" => v}), do: v
  defp value_of(other), do: other

  defp tool_of(%{meta: meta}) when is_map(meta),
    do: Map.get(meta, :tool_name) || Map.get(meta, "tool_name")

  defp tool_of(_), do: nil

  defp step_of(%{meta: meta}) when is_map(meta), do: Map.get(meta, :step)
  defp step_of(_), do: nil

  defp ok?(%{ok: true}), do: true
  defp ok?(%{"ok" => true}), do: true
  defp ok?(_), do: false
end
