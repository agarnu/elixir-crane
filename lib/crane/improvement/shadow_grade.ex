# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ShadowGrade do
  @moduledoc """
  Grades completed curiosity-loop cycles in shadow, meaning the grade is recorded for review
  and does not replace the loop's own grade. For a cycle it assembles an evidence bundle from
  the goal, the job's close text, a clipped tool trail, the loop's mechanical grade, and
  per-verdict anchor facts, then has a committee of seats deliberate on one grade: real,
  restatement, ungrounded, blocked, or no-run. Grading runs after each cycle when the mode
  config is on, or retrospectively for a given job id. Each result is appended as a row to the
  shadow decider stream, separate from the curiosity stream it reads from, and failures come
  back as error rows or error tuples rather than raised exceptions.
  - after_cycle/1 starts a live grade when the mode is on
  - grade/2 grades a job by id from its cycle_completed event and event log
  - grade_inputs/2 runs the committee and builds the row
  - bundle/3 labels evidence ids G, L, T1 onward, C, N, and A1 onward, and clips oversized
    text
  - mode/0 reads the curiosity_shadow_grade_mode config key
  """

  require Logger

  alias Crane.Auditor.{Committee, Seats}
  alias Crane.EventLog
  alias Crane.Improvement.CycleGrounding

  @stream "improvement:shadow_decider"
  @event "curiosity_cycle_shadow_graded"
  @curiosity_stream "improvement:curiosity"
  @rubric "curiosity-grade-v1.2"
  @grades ~w(real restatement ungrounded blocked no-run)

  @goal_chars 5_000
  @close_chars 4_000
  @trail_budget 36_000
  @entry_max 4_000
  @entry_min 400
  @trail_entries 48
  @anchor_jobs 4
  @anchor_chars 1_800
  @reason_chars 300
  @job_read_limit 500
  @facts_anchors 8
  @beside_anchors 6
  @span_chars 160
  @added_words 12
  @judgments_kept 12
  @proposition_chars 300
  @trail_types ~w(tool_call tool_result loop_warning progress_warning auto_done)

  def stream, do: @stream
  def event, do: @event
  def grades, do: @grades
  def rubric, do: @rubric

  def mode, do: Application.get_env(:crane, :curiosity_shadow_grade_mode, :on)

  @spec after_cycle(map()) :: :ok
  def after_cycle(%{} = cycle) do
    if mode() == :on do
      Task.start(fn -> grade_inputs(cycle, mode: "live") end)
    end

    :ok
  rescue
    e ->
      Logger.warning("[shadow_grade] after_cycle failed: #{Exception.message(e)}")
      :ok
  end

  def after_cycle(_), do: :ok

  @spec grade(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def grade(job_id, opts \\ []) when is_binary(job_id) do
    with {:ok, cycle} <- cycle_row(job_id),
         {:ok, newest_first, _} <- EventLog.fetch("job:#{job_id}", @job_read_limit) do
      events = Enum.reverse(newest_first)

      inputs =
        cycle
        |> Map.put("goal", goal_of(events))
        |> Map.put("close", close_of(events))
        |> Map.put("events", events)

      grade_inputs(inputs, Keyword.put_new(opts, :mode, "retro"))
    else
      {:error, reason} -> {:error, reason}
      other -> {:error, other}
    end
  end

  @doc false
  def grade_inputs(inputs, opts) do
    job_id = inputs["job_id"]
    events = chronological(inputs["events"] || [])

    anchors =
      anchor_records(inputs["goal"], job_id, Keyword.get(opts, :anchor_fn, &job_record_text/1))

    bundle = bundle(inputs, events, anchors)

    row =
      case seats(job_id, opts) do
        {:ok, seats} ->
          case Committee.deliberate(brief(job_id, bundle), seats,
                 max_rounds: Keyword.get(opts, :max_rounds, 3),
                 parallel: Keyword.get(opts, :parallel, true)
               ) do
            {:ok, result} -> row(inputs, bundle, result, opts)
            {:error, reason} -> error_row(inputs, bundle, reason, opts)
          end

        {:error, reason} ->
          error_row(inputs, bundle, reason, opts)
      end

    if Keyword.get(opts, :record, true), do: EventLog.append(@stream, @event, row)
    {:ok, row}
  rescue
    e ->
      Logger.warning(
        "[shadow_grade] grade failed for #{inspect(inputs["job_id"])}: #{Exception.message(e)}"
      )

      {:error, {:raised, Exception.message(e)}}
  end

  defp seats(job_id, opts) do
    case Keyword.get(opts, :seats) do
      [_ | _] = scripted ->
        {:ok, Seats.seats_for(scripted, job_id)}

      _ ->
        with {:ok, specs} <- Seats.assign() do
          {:ok,
           Seats.seats_for(specs, job_id,
             budget_check: :system,
             call_class: :memory,
             label: "shadowgrade"
           )}
        end
    end
  end

  defp row(inputs, bundle, result, opts) do
    {grade, basis} =
      cond do
        Enum.all?(result.final, &(&1.verdict == :abstain)) ->
          {nil, "abstained"}

        result.basis == :escalated ->
          {nil, "split"}

        true ->
          {if(result.verdict in @grades, do: result.verdict, else: nil), to_string(result.basis)}
      end

    reason_seat = Enum.find(result.final, &(&1.verdict == grade)) || hd(result.final)

    base_row(inputs, bundle, opts)
    |> Map.merge(%{
      "grade" => grade,
      "basis" => basis,
      "grounding_agree" => grounding_agree(grade, inputs["grounding"]),
      "reason" => clip_reason(reason_seat.summary),
      "crux_evidence" => Enum.take(reason_seat.crux_evidence, 8),
      "verdict_judgments" => judgments(reason_seat),
      "seats" =>
        Enum.map(result.final, fn p ->
          %{
            "seat" => p.seat,
            "model" => Enum.find_value(result.seats, &(&1.id == p.seat && &1.model)),
            "grade" => if(p.verdict == :abstain, do: "abstain", else: p.verdict),
            "confidence" => p.confidence,
            "error" => p.error && inspect(p.error) |> String.slice(0, 200)
          }
        end),
      "rounds" => result.rounds_run,
      "calls" => result.calls,
      "mutually_exclusive_read" => result.impasse.mutually_exclusive_read
    })
  end

  defp error_row(inputs, bundle, reason, opts) do
    base_row(inputs, bundle, opts)
    |> Map.merge(%{
      "grade" => nil,
      "basis" => "error",
      "grounding_agree" => nil,
      "reason" => inspect(reason) |> String.slice(0, @reason_chars)
    })
  end

  defp base_row(inputs, bundle, opts) do
    %{
      "job_id" => inputs["job_id"],
      "topic_id" => inputs["topic_id"],
      "rubric" => @rubric,
      "mode" => to_string(Keyword.get(opts, :mode, "live")),
      "loop_outcome" => inputs["outcome"],
      "grounding" => inputs["grounding"],
      "anchors_named" => bundle.referents,
      "trail_entries" => bundle.trail_count,
      "evidence_cut" => bundle.cuts,
      "halted" => bundle.halted,
      "anchor_facts" => Enum.map(bundle.anchor_facts, &anchor_fact_summary/1),
      "graded_at" => DateTime.to_iso8601(DateTime.utc_now())
    }
  end

  defp anchor_fact_summary(n) do
    %{
      "id" => n.id,
      "verdict" => n.verdict,
      "new" => length(n.new),
      "confirmed" => length(n.confirmed),
      "given_only" => length(n.given_only),
      "unbacked" => length(n.unbacked)
    }
  end

  defp judgments(%{extra: %{"verdicts" => list}}) when is_list(list) do
    list
    |> Enum.filter(&is_map/1)
    |> Enum.take(@judgments_kept)
    |> Enum.map(fn m ->
      %{
        "id" => str_or_nil(m["id"]),
        "follows_from" =>
          m["follows_from"] |> List.wrap() |> Enum.map(&to_string/1) |> Enum.take(8),
        "proposition" => m["proposition"] |> str_or_nil() |> clip_text(@proposition_chars),
        "in_goal" => bool_or_nil(m["in_goal"]),
        "in_trail" => bool_or_nil(m["in_trail"]),
        "judgment" => str_or_nil(m["judgment"])
      }
    end)
  end

  defp judgments(_), do: []

  defp str_or_nil(s) when is_binary(s), do: s
  defp str_or_nil(n) when is_number(n), do: to_string(n)
  defp str_or_nil(_), do: nil

  defp bool_or_nil(b) when is_boolean(b), do: b
  defp bool_or_nil(_), do: nil

  defp clip_text(nil, _), do: nil
  defp clip_text(text, limit), do: text |> clip(limit) |> elem(0)

  defp clip_reason(nil), do: nil

  defp clip_reason(text) do
    text = text |> String.replace(~r/\s+/, " ") |> String.trim()

    if String.length(text) > @reason_chars,
      do: String.slice(text, 0, @reason_chars - 1) <> "…",
      else: text
  end

  @spec grounding_agree(String.t() | nil, String.t() | nil) :: boolean() | nil
  def grounding_agree(_grade, nil), do: nil
  def grounding_agree("real", grounding), do: grounding == "grounded"

  def grounding_agree(grade, grounding) when grade in ["restatement", "ungrounded"],
    do: grounding != "grounded"

  def grounding_agree(_, _), do: nil

  @doc false
  def brief(job_id, bundle) do
    %{
      kind: "curiosity-cycle grade (shadow)",
      scope: job_id,
      charter: charter(),
      question: question(),
      evidence: bundle.evidence,
      verdicts: @grades,
      format: format()
    }
  end

  def charter do
    """
    You are one seat of a three-seat committee grading ONE completed research cycle of crane's curiosity loop.
    A research job was given a topic with sub-claims (evidence G), worked with tools (the trail, evidence T1..Tn),
    and wrote a close with VERDICT lines (evidence C). The loop graded itself mechanically (evidence L). Records the
    topic names are shown as they are in the store (evidence A1..). Grade the cycle YOURSELF, against its own tool
    trail — the loop's grade is not evidence (it has graded restatements `succeeded`):

    - real — at least one verdict follows from a record the job actually read (a tool_result in its trail: a
      job_record, a file, a query) and says something the topic did not already say.
    - restatement — verdicts only restate the topic's own premise.
    - ungrounded — a verdict cites something that is not in its trail.
    - blocked — no verdicts, or only GENUINELY_OPEN with a notify (a new question for engineer).
    - no-run — skip, halt, or crash.

    Precedence: no-run beats blocked. A job the loop HALTED (evidence L says halted=true: a no-progress or repeat
    guard, a step budget, a crash) that has no KEEP/DISCARD verdict is no-run, whatever it wrote on the way out;
    blocked is a job that ran to its own end and wrote no verdicts, or only GENUINELY_OPEN with a notify.

    The loop's `grounding` field is crane's own mechanical form of this rule: grounded (the close names an id,
    timestamp, sha, module, path or quoted span that occurs in an ok observation of a read tool), restated (every
    anchor was already in the goal), unbacked (an anchor in neither), bare (names nothing). What it does not catch
    is a restatement over records that WERE read and a misread of a record — those are yours to grade. Treat it as
    a lead, not a verdict.

    Grade each KEEP/DISCARD verdict FIRST, then the cycle. Evidence N lists, per verdict, the anchors its own text
    names, binned mechanically: new (in a trail entry, not in G), confirmed (in G and in a trail entry — the job
    re-read a record the goal already named), given only (in G, never read), unbacked (in neither); and quotes
    what G already says about the confirmed ones. A verdict whose anchors are all confirmed cites nothing the goal
    did not name. It is still real if it states a PROPOSITION — a status, a count, a value, a cause, an ending —
    that a trail entry shows AND G does not state: quote the proposition from the entry and point at where G
    lacks it. If every proposition it asserts about those records is already in G, it is a restatement, however
    many records the job re-read; that is the error the windows most often correct. A proposition the trail entry
    does not show is unbacked (ungrounded), even when the id is confirmed.

    For each confirmed anchor, N puts G's words about that record and C's words about it side by side, with the
    words C adds. Read the pair: "(complete/unverified)" in G and "status=complete, verdict=unchecked" in C are
    the same proposition in other words — in_goal is true and the verdict is restated. Only a status, ending,
    count, cause or value that G's words do not carry makes in_goal false.

    Read the trail entries themselves. A verdict about a record "follows from" it only if the entry that was read
    actually shows it; a claim about parts of a record the trail never fetched is not in the trail.
    """
  end

  defp question do
    "First, for each KEEP/DISCARD verdict in C: which trail entry it follows from, the proposition it adds, " <>
      "whether G already states that proposition, whether the entry shows it. " <>
      "Then: which ONE grade does this cycle earn — real, restatement, ungrounded, blocked or no-run? " <>
      "Your summary is the one-line reason, citing the evidence ids you read (e.g. \"C's c1 KEEP quotes T7, not in G\")."
  end

  defp format do
    """
    ANSWER FORMAT — one JSON object, nothing else, the per-verdict list FIRST:
    {"verdicts": [{"id": "ca-1", "follows_from": ["T7"],
                   "proposition": "the fact this verdict adds, quoted from the entry it follows from",
                   "in_goal": true | false, "in_trail": true | false,
                   "judgment": "new" | "restated" | "unbacked" | "open"}],
     "verdict": "real" | "restatement" | "ungrounded" | "blocked" | "no-run",
     "confidence": 0.0-1.0,
     "summary": "ONE line: the reason, citing evidence ids",
     "findings": [{"evidence": "T7", "finding": "..."}],
     "crux": "the one reading of the evidence your grade turns on",
     "crux_evidence": ["T7"],
     "movable": true | false}
    "judgment": new = in a trail entry and not in G; restated = G already states it; unbacked = no trail entry shows
    it; open = the verdict is GENUINELY_OPEN or asserts nothing. A cycle is real only if some verdict is new.
    """
  end

  @spec bundle(map(), [map()], [{String.t(), String.t()}]) :: map()
  def bundle(inputs, events, anchors) do
    {goal, goal_cut} = clip(inputs["goal"] || "(no goal recorded)", @goal_chars)
    {close, close_cut} = clip(inputs["close"] || "(no close text recorded)", @close_chars)

    trail = trail(events)
    shown = Enum.take(trail, -@trail_entries)
    hidden = length(trail) - length(shown)

    caps = water_fill(Enum.map(shown, fn {_, text} -> String.length(text) end), @trail_budget)

    {trail_items, entry_cuts} =
      shown
      |> Enum.zip(caps)
      |> Enum.map(fn {{n, text}, cap} ->
        {t, cut} = clip(text, cap)
        {%{id: "T#{n}", text: t}, cut}
      end)
      |> Enum.unzip()

    trail_items =
      if hidden > 0,
        do: [
          %{
            id: "T0",
            text:
              "[… #{hidden} earlier trail entries not shown; T-numbers are positions in the job's own record]"
          }
          | trail_items
        ],
        else: trail_items

    anchor_items =
      anchors
      |> Enum.with_index(1)
      |> Enum.map(fn {{id, text}, i} ->
        {t, cut} = clip(text, @anchor_chars)

        {%{
           id: "A#{i}",
           text: "record of #{id} (read by this committee, not necessarily by the job):\n" <> t
         }, cut}
      end)

    cuts =
      [
        goal_cut && "goal",
        close_cut && "close",
        hidden > 0 && "trail:#{hidden}_entries",
        Enum.count(entry_cuts, & &1) > 0 && "trail_entries:#{Enum.count(entry_cuts, & &1)}",
        Enum.count(anchor_items, &elem(&1, 1)) > 0 &&
          "anchors:#{Enum.count(anchor_items, &elem(&1, 1))}"
      ]
      |> Enum.filter(& &1)

    halted = halted(events)

    facts =
      anchor_facts(
        inputs["close"],
        inputs["goal"],
        CycleGrounding.evidence(events, inputs["job_id"]),
        inputs["job_id"]
      )

    evidence =
      [
        %{id: "G", text: "THE GOAL the job was given:\n" <> goal},
        %{id: "L", text: loop_line(inputs, halted)}
      ] ++
        trail_items ++
        [
          %{id: "C", text: "THE CLOSE (the job's final text):\n" <> close},
          %{id: "N", text: facts_text(facts)}
        ] ++
        Enum.map(anchor_items, &elem(&1, 0))

    %{
      evidence: evidence,
      cuts: cuts,
      trail_count: length(trail),
      referents: Enum.map(anchors, &elem(&1, 0)),
      halted: halted.halted,
      anchor_facts: facts
    }
  end

  @spec halted([map()]) :: %{halted: boolean(), reason: String.t() | nil, step: integer() | nil}
  def halted(events) do
    auto = Enum.find(events, &(&1.type == "auto_done"))
    done_halted? = Enum.any?(events, &(&1.type == "done" and &1.payload["halted"] == true))

    %{
      halted: done_halted? or auto != nil,
      reason: auto && to_string(auto.payload["reason"] || "auto_done"),
      step: auto && auto.payload["step"]
    }
  end

  @spec anchor_facts(String.t() | nil, String.t() | nil, [String.t()], String.t() | nil) :: [
          map()
        ]
  def anchor_facts(close, goal, evidence, own_job_id) do
    evid = Enum.map_join(evidence, " ", &norm/1)
    goal_n = norm(goal)

    goal_lines =
      (goal || "") |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))

    close
    |> CycleGrounding.verdict_segments()
    |> Enum.map(fn {id, segment} ->
      bins =
        segment
        |> CycleGrounding.anchors(own_job_id)
        |> Enum.group_by(fn a ->
          read? = String.contains?(evid, a)
          given? = goal_n != "" and String.contains?(goal_n, a)

          cond do
            read? and given? -> :confirmed
            read? -> :new
            given? -> :given_only
            true -> :unbacked
          end
        end)

      confirmed = Map.get(bins, :confirmed, [])
      given_only = Map.get(bins, :given_only, [])

      beside =
        (confirmed ++ given_only)
        |> Enum.take(@beside_anchors)
        |> Enum.map(fn a ->
          g = span(goal_line_for(goal_lines, id, a), a)
          c = span(segment, a)
          %{anchor: a, g: g, c: c, added: added_words(c, g, a)}
        end)

      %{
        id: id,
        verdict: verdict_word(segment),
        new: Map.get(bins, :new, []),
        confirmed: confirmed,
        given_only: given_only,
        unbacked: Map.get(bins, :unbacked, []),
        beside: beside
      }
    end)
    |> Enum.sort_by(&position_in(close, &1.id))
  end

  defp goal_line_for(goal_lines, id, anchor) do
    naming = Enum.filter(goal_lines, &String.contains?(String.downcase(&1), anchor))
    Enum.find(naming, &String.starts_with?(&1, "- #{id}:")) || List.first(naming)
  end

  @spec span(String.t() | nil, String.t()) :: String.t() | nil
  def span(nil, _anchor), do: nil

  def span(text, anchor) do
    line = text |> String.split("\n") |> Enum.find(&String.contains?(String.downcase(&1), anchor))

    case line do
      nil ->
        nil

      l ->
        [before | rest] = String.split(String.downcase(l), anchor)
        after_ = Enum.join(rest, anchor)
        b = String.slice(before, -@span_chars, @span_chars) || ""
        a = String.slice(after_, 0, @span_chars)

        if(String.length(before) > String.length(b), do: "…", else: "") <>
          b <> anchor <> a <> if(String.length(after_) > String.length(a), do: "…", else: "")
    end
  end

  defp added_words(c, g, anchor) do
    words = fn s ->
      ~r/[a-z][a-z0-9_]{3,}/
      |> Regex.scan(String.downcase(s || ""))
      |> List.flatten()
      |> MapSet.new()
    end

    MapSet.difference(words.(c), MapSet.union(words.(g), words.(anchor)))
    |> Enum.sort()
    |> Enum.take(@added_words)
  end

  defp verdict_word(segment) do
    case Regex.run(~r/\AVERDICT\s+\S+?:\s*(KEEP|DISCARD|GENUINELY_OPEN)/i, segment) do
      [_, w] -> String.downcase(w)
      _ -> "?"
    end
  end

  defp position_in(close, id) do
    case :binary.match(close || "", "VERDICT #{id}:") do
      {pos, _} -> pos
      :nomatch -> 1_000_000
    end
  end

  @doc false
  def facts_text([]) do
    "PER-VERDICT ANCHOR FACTS (mechanical): the close has no VERDICT line."
  end

  def facts_text(newness) do
    lines =
      Enum.map(newness, fn n ->
        head =
          "- #{n.id} #{String.upcase(n.verdict)}: new (read, not in G): #{bin(n.new)} · " <>
            "confirmed (in G and read): #{bin(n.confirmed)} · given only (in G, never read): #{bin(n.given_only)} · " <>
            "unbacked (in neither): #{bin(n.unbacked)}"

        case n.beside do
          [] ->
            head

          beside ->
            head <>
              "\n" <>
              Enum.map_join(beside, "\n", fn b ->
                "  · #{b.anchor} — G says: «#{b.g || "(not on one line)"}» — C says: «#{b.c || "(not on one line)"}» — " <>
                  "words C adds here: #{if(b.added == [], do: "none", else: Enum.join(b.added, ", "))}"
              end)
        end
      end)

    "PER-VERDICT ANCHOR FACTS (mechanical; anchors = the ids, dates, times, shas, modules, paths and quoted spans " <>
      "in the verdict's own text, matched against every ok read in the trail and against G). For each confirmed " <>
      "anchor, G's words about it and C's words about it are shown side by side: read them as a pair and decide " <>
      "whether C states something about that record which G does not, or renames what G says:\n" <>
      Enum.join(lines, "\n")
  end

  defp bin([]), do: "none"

  defp bin(anchors) do
    shown = Enum.take(anchors, @facts_anchors)
    more = length(anchors) - length(shown)
    Enum.join(shown, ", ") <> if(more > 0, do: " [… #{more} more]", else: "")
  end

  defp norm(nil), do: ""
  defp norm(s) when is_binary(s), do: s |> String.downcase() |> String.replace(~r/\s+/, " ")
  defp norm(other), do: other |> inspect(limit: :infinity, printable_limit: :infinity) |> norm()

  @spec water_fill([non_neg_integer()], pos_integer()) :: [pos_integer()]
  def water_fill(lengths, budget) do
    {caps, _, _} =
      lengths
      |> Enum.with_index()
      |> Enum.sort_by(&elem(&1, 0))
      |> Enum.reduce({%{}, budget, length(lengths)}, fn {len, i}, {caps, left, n} ->
        share = if n > 0, do: div(max(left, 0), n), else: 0
        cap = len |> min(share) |> max(@entry_min) |> min(@entry_max)
        {Map.put(caps, i, cap), left - min(len, cap), n - 1}
      end)

    Enum.map(0..(length(lengths) - 1)//1, &Map.fetch!(caps, &1))
  end

  defp loop_line(c, halted) do
    halt =
      if halted.halted,
        do:
          "halted=true (#{halted.reason || "done halted"}#{if halted.step, do: " at step #{halted.step}", else: ""})",
        else: "halted=false (ran to its own end)"

    "THE LOOP'S OWN MECHANICAL GRADE (cycle_completed): outcome=#{c["outcome"] || "?"}, " <>
      "sub_claims_resolved=#{c["sub_claims_resolved"] || 0}, grounding=#{c["grounding"] || "(not computed for this cycle)"}, " <>
      "anchors_read=#{inspect(c["anchors_read"] || [])}, verdicts_unsupported=#{c["verdicts_unsupported"] || 0}, " <>
      "verdicts_out_of_scope=#{inspect(c["verdicts_out_of_scope"] || [])}, " <>
      "effects_claimed_unrecorded=#{inspect(c["effects_claimed_unrecorded"] || [])}, " <> halt
  end

  @spec trail([map()]) :: [{pos_integer(), String.t()}]
  def trail(events) do
    events
    |> Enum.with_index(1)
    |> Enum.take_while(fn {e, _} -> e.type != "done" end)
    |> Enum.filter(fn {e, _} -> e.type in @trail_types end)
    |> Enum.map(fn {e, n} -> {n, entry_text(e)} end)
  end

  defp entry_text(%{type: "tool_call", payload: p}),
    do: "tool_call #{p["tool"]} #{encode(p["params"])}"

  defp entry_text(%{type: "tool_result", payload: p}) do
    status = if p["ok"] == false or Map.has_key?(p, "error"), do: "ERROR", else: "ok"
    body = p["value"] || p["error"] || p["result"] || Map.drop(p, ["tool", "ok"])
    body = if is_binary(body), do: String.replace(body, "\\n", "\n"), else: encode(body)
    "tool_result #{p["tool"]} #{status}: #{body}"
  end

  defp entry_text(%{type: type, payload: p}), do: "#{type} #{encode(p)}"

  defp encode(v) do
    case Jason.encode(v) do
      {:ok, s} -> s
      _ -> inspect(v)
    end
  end

  def clip(text, limit) when is_binary(text) do
    n = String.length(text)

    if n > limit,
      do: {String.slice(text, 0, limit) <> " [… #{n - limit} chars cut]", true},
      else: {text, false}
  end

  def clip(other, limit), do: clip(inspect(other), limit)
  @doc false
  def goal_of(events),
    do: Enum.find_value(events, fn e -> e.type == "job_asked" && e.payload["goal"] end)

  def close_of(events) do
    events
    |> Enum.filter(&(&1.type == "done" and is_binary(&1.payload["result"])))
    |> List.last()
    |> case do
      nil -> nil
      e -> inner_result(e.payload["result"])
    end
  end

  @doc false
  def inner_result(text) do
    case Regex.run(~r/(?:^|[{,]\s*)result: "((?:[^"\\]|\\.)*)"/s, text) do
      [_, inner] -> unescape(inner)
      _ -> text
    end
  end

  defp unescape(s) do
    s
    |> String.replace(~r/\\(.)/s, fn <<"\\", c::binary>> ->
      case c do
        "n" -> "\n"
        "t" -> "\t"
        other -> other
      end
    end)
  end

  defp chronological([%{id: a}, %{id: b} | _] = events)
       when is_integer(a) and is_integer(b) and a > b,
       do: Enum.reverse(events)

  defp chronological(events), do: events

  defp cycle_row(job_id) do
    case EventLog.fetch(@curiosity_stream, 10_000) do
      {:ok, events, _} ->
        case Enum.find(events, &(&1.type == "cycle_completed" and &1.payload["job_id"] == job_id)) do
          nil -> {:error, :no_cycle_completed}
          e -> {:ok, e.payload}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp anchor_records(goal, job_id, anchor_fn) do
    goal
    |> CycleGrounding.referents_in()
    |> Enum.filter(&String.starts_with?(&1, "job-"))
    |> Enum.reject(&(&1 == job_id))
    |> Enum.uniq()
    |> Enum.take(@anchor_jobs)
    |> Enum.flat_map(fn id ->
      case safe(anchor_fn, id) do
        text when is_binary(text) and text != "" -> [{id, text}]
        _ -> []
      end
    end)
  end

  defp safe(fun, id) do
    fun.(id)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  @anchor_record_window 3_000
  @doc false
  def job_record_text(id) do
    case Crane.Tools.JobRecord.execute(%{
           "action" => "get",
           "job_id" => id,
           window: @anchor_record_window
         }) do
      {:ok, %{record: text}} when is_binary(text) -> text
      {:ok, %{found: false}} -> "(no record exists under this id)"
      _ -> nil
    end
  end
end
