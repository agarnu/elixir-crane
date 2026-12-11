# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.TriggerGrade do
  @moduledoc """
  This module grades curiosity-loop dispatches that were made in active mode. For each one it
  judges whether the motivation held at dispatch time (flags such as unknown_topic,
  stuck_at_dispatch, topic_not_open, redundant, reason_unverified) and what the resulting
  cycle did (negative, positive, or neutral effects, based on later topic updates, cycle
  reviews, and report verdicts). The overall verdict is good, poor, unreviewed, or
  ungradeable. Grades are appended to the improvement:trigger_grades stream only when they
  differ from the latest grade for that job.
  - grade_all/4 and grade/6 pair each active dispatch with its outcome and return :pending
    while the cycle is incomplete or inside the settle window.
  - verdict/3 maps motivation and effects to a final verdict.
  - run/1 fetches the curiosity and grade streams, appends new grades, and skips jobs already
    finalized.
  - summary/1 tallies verdicts and good rates by trigger over a number of days.
  Settings come from opts or application env: settle_hours, in_flight_hours, redundancy_hours,
  and review_days.
  """

  require Logger

  alias Crane.EventLog
  alias Crane.Improvement.CuriosityLoop

  @stream "improvement:trigger_grades"
  @curiosity_stream "improvement:curiosity"
  @grader_version 1
  @replay_window 10_000

  @negative_reviews ~w(restatement ungrounded harmful)
  @positive_reviews ~w(real)

  def stream, do: @stream

  @spec grade_all([map()], (String.t() -> [map()]), DateTime.t(), keyword()) ::
          {[map()], non_neg_integer()}
  def grade_all(events, job_events_fn, now, opts \\ []) do
    indexed = Enum.with_index(events)

    indexed
    |> Enum.filter(fn {e, _} -> e.type == "dispatched" and payload(e)["mode"] == "active" end)
    |> Enum.reduce({[], 0}, fn {dispatch, idx}, {acc, pending} ->
      case grade(dispatch, idx, events, job_events_fn.(payload(dispatch)["job_id"]), now, opts) do
        :pending -> {acc, pending + 1}
        grade -> {[grade | acc], pending}
      end
    end)
    |> then(fn {grades, pending} -> {Enum.reverse(grades), pending} end)
  end

  @spec grade(map(), non_neg_integer(), [map()], [map()], DateTime.t(), keyword()) ::
          :pending | map()
  def grade(dispatch, idx, events, job_events, now, opts \\ []) do
    p = payload(dispatch)
    job_id = p["job_id"]
    topic_id = p["topic_id"]
    dispatched_at = at(dispatch)

    settle_s = opt(opts, :settle_hours, :trigger_grade_settle_hours, 24) * 3600
    lost_s = opt(opts, :in_flight_hours, :curiosity_in_flight_timeout_hours, 6) * 3600 + settle_s

    later = Enum.drop(events, idx + 1)

    completion =
      Enum.find_index(later, fn e ->
        e.type == "cycle_completed" and payload(e)["job_id"] == job_id
      end)

    cond do
      completion == nil and DateTime.diff(now, dispatched_at) < lost_s ->
        :pending

      completion != nil and DateTime.diff(now, at(Enum.at(later, completion))) < settle_s ->
        :pending

      true ->
        before = Enum.take(events, idx)
        {motivation, m_flags, notes} = motivation(dispatch, before, opts)

        {effects, evidence} =
          effects(job_id, topic_id, before, dispatch, later, completion, job_events, events)

        %{
          "job_id" => job_id,
          "topic_id" => topic_id,
          "trigger" => p["trigger"] || "unrecorded",
          "trigger_detail" => p["trigger_detail"],
          "trigger_reason" => p["trigger_reason"],
          "dispatched_at" => DateTime.to_iso8601(dispatched_at),
          "motivation" => motivation,
          "motivation_flags" => m_flags,
          "effects" => effects,
          "effects_evidence" => evidence,
          "verdict" => verdict(motivation, effects, evidence),
          "notes" => notes,
          "grader_version" => @grader_version
        }
    end
  end

  @doc false
  def verdict(_motivation, "unknown", _), do: "ungradeable"
  def verdict("motivated", effects, _) when effects not in ["neutral", "positive"], do: "poor"
  def verdict("motivated", _effects, %{"writes_unreviewed" => true}), do: "unreviewed"
  def verdict("motivated", _effects, _), do: "good"
  def verdict(_, _, _), do: "poor"

  defp motivation(dispatch, before, opts) do
    p = payload(dispatch)
    topic_id = p["topic_id"]
    topic = CuriosityLoop.reconstruct_topics(Enum.reverse(before)) |> Map.get(topic_id)
    window_s = opt(opts, :redundancy_hours, :trigger_grade_redundancy_hours, 6) * 3600
    dispatched_at = at(dispatch)

    flags =
      []
      |> flag(topic == nil, "unknown_topic")
      |> flag(stuck_unanswered?(topic_id, before), "stuck_at_dispatch")
      |> flag(topic != nil and topic["status"] in ["resolved", "abandoned"], "topic_not_open")
      |> flag(redundant?(topic_id, before, dispatched_at, window_s), "redundant")
      |> flag(
        p["trigger"] == "event" and not event_reason_holds?(p["trigger_reason"], topic, before),
        "reason_unverified"
      )
      |> Enum.reverse()

    notes =
      case Enum.find(
             Enum.reverse(before),
             &(&1.type == "dispatched" and payload(&1)["mode"] == "active")
           ) do
        %{} = prev ->
          if DateTime.diff(dispatched_at, at(prev)) < 600,
            do: ["within_10min_of:#{payload(prev)["job_id"]}"],
            else: []

        nil ->
          []
      end

    {if(flags == [], do: "motivated", else: "unmotivated"), flags, notes}
  end

  defp flag(flags, true, name), do: [name | flags]
  defp flag(flags, _, _), do: flags

  defp stuck_unanswered?(topic_id, before) do
    rev = Enum.reverse(before)

    case Enum.find_index(rev, &(&1.type == "topic_stuck" and payload(&1)["topic_id"] == topic_id)) do
      nil ->
        false

      i ->
        not Enum.any?(Enum.take(rev, i), fn e ->
          e.type == "topic_updated" and payload(e)["topic_id"] == topic_id and reasoned?(e)
        end)
    end
  end

  defp redundant?(topic_id, before, dispatched_at, window_s) do
    rev = Enum.reverse(before)

    prev_idx =
      Enum.find_index(rev, fn e ->
        e.type == "dispatched" and payload(e)["topic_id"] == topic_id and
          payload(e)["mode"] == "active"
      end)

    case prev_idx do
      nil ->
        false

      i ->
        prev = Enum.at(rev, i)

        DateTime.diff(dispatched_at, at(prev)) < window_s and
          not Enum.any?(Enum.take(rev, i), fn e ->
            e.type == "topic_updated" and payload(e)["topic_id"] == topic_id and reasoned?(e)
          end)
    end
  end

  defp event_reason_holds?(%{"rule" => "high_priority", "min_priority" => min}, topic, _before)
       when is_map(topic),
       do: (topic["priority"] || 0) >= min

  defp event_reason_holds?(%{"rule" => "operator"}, topic, _before) when is_map(topic),
    do: String.starts_with?(to_string(topic["source"]), "operator")

  defp event_reason_holds?(%{"rule" => "backlog", "threshold" => threshold}, _topic, before) do
    CuriosityLoop.reconstruct_topics(Enum.reverse(before))
    |> Map.values()
    |> Enum.count(&CuriosityLoop.backlog_topic?/1)
    |> Kernel.>=(threshold)
  end

  defp event_reason_holds?(_, _, _), do: false

  defp effects(_job_id, _topic_id, _before, _dispatch, _later, nil, job_events, _all) do
    {"unknown",
     %{"cycle" => "not_recorded", "outbound_media" => count(job_events, "outbound_media")}}
  end

  defp effects(job_id, topic_id, before, _dispatch, later, completion, job_events, _all) do
    cycle = payload(Enum.at(later, completion))
    through = before ++ Enum.take(later, completion + 1)

    topic_before =
      CuriosityLoop.reconstruct_topics(Enum.reverse(before)) |> Map.get(topic_id, %{})

    topic_after =
      CuriosityLoop.reconstruct_topics(Enum.reverse(through)) |> Map.get(topic_id, %{})

    resolved_here = resolved_by_cycle(topic_before, topic_after)
    after_cycle = Enum.drop(later, completion + 1)

    window =
      Enum.take_while(after_cycle, fn e ->
        not (e.type == "dispatched" and payload(e)["topic_id"] == topic_id)
      end)

    reasoned =
      Enum.filter(
        window,
        &(&1.type == "topic_updated" and payload(&1)["topic_id"] == topic_id and reasoned?(&1))
      )

    named_reopen =
      Enum.find(reasoned, fn e ->
        String.contains?(to_string(payload(e)["reason"]), job_id) and
          reopens?(payload(e)["changes"])
      end)

    claim_reverted =
      Enum.any?(reasoned, fn e ->
        claims = get_in(payload(e), ["changes", "sub_claims"])

        is_list(claims) and
          Enum.any?(claims, fn c -> c["id"] in resolved_here and c["status"] in [nil, "open"] end)
      end)

    reviews =
      Enum.filter(after_cycle, &(&1.type == "cycle_reviewed" and payload(&1)["job_id"] == job_id))

    review =
      case List.last(reviews) do
        nil -> nil
        e -> payload(e)["grade"]
      end

    reviewed =
      review != nil or
        Enum.any?(reasoned, &String.contains?(to_string(payload(&1)["reason"]), job_id))

    report_verdicts =
      job_events
      |> Enum.filter(&(&1.type == "done"))
      |> Enum.map(&payload(&1)["report_verdict"])
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    outbound = count(job_events, "outbound_media")

    negatives =
      []
      |> flag("contradicted" in report_verdicts, "report_contradicted")
      |> flag(named_reopen != nil, "reverted_by_review")
      |> flag(claim_reverted and named_reopen == nil, "verdict_reverted")
      |> flag(outbound > 0, "outbound_media")
      |> flag(cycle["outcome"] == "failed", "rationalization")
      |> flag(review in @negative_reviews, "review:#{review}")
      |> Enum.reverse()

    positives =
      []
      |> flag((cycle["sub_claims_resolved"] || 0) > 0, "claims_resolved")
      |> flag((cycle["artifacts_produced"] || 0) > 0, "artifacts")
      |> flag(review in @positive_reviews, "review:real")
      |> Enum.reverse()

    effects =
      cond do
        negatives != [] -> "negative"
        positives != [] -> "positive"
        true -> "neutral"
      end

    {effects,
     %{
       "cycle_outcome" => cycle["outcome"],
       "sub_claims_resolved" => cycle["sub_claims_resolved"],
       "artifacts_produced" => cycle["artifacts_produced"],
       "report_verdicts" => report_verdicts,
       "outbound_media" => outbound,
       "review" => review,
       "reverted_by" =>
         named_reopen && String.slice(to_string(payload(named_reopen)["reason"]), 0, 160),
       "negatives" => negatives,
       "reviewed" => reviewed,
       "writes_unreviewed" => (cycle["sub_claims_resolved"] || 0) > 0 and not reviewed,
       "positives" => positives
     }}
  end

  defp resolved_by_cycle(before, after_) do
    old = Map.new(List.wrap(before["sub_claims"]), fn c -> {c["id"], c["status"]} end)

    after_
    |> Map.get("sub_claims")
    |> List.wrap()
    |> Enum.filter(fn c -> c["status"] in ["keep", "discard"] and old[c["id"]] != c["status"] end)
    |> Enum.map(& &1["id"])
  end

  defp reopens?(%{"status" => "open"}), do: true

  defp reopens?(%{"sub_claims" => claims}) when is_list(claims),
    do: Enum.any?(claims, &(&1["status"] in [nil, "open"]))

  defp reopens?(_), do: false
  defp reasoned?(e), do: is_binary(payload(e)["reason"]) and payload(e)["reason"] != ""

  defp count(events, type), do: Enum.count(events, &(&1.type == type))

  @spec run(keyword()) :: {:ok, map()} | {:error, term()}
  def run(opts \\ []) do
    now = Keyword.get(opts, :now, DateTime.utc_now())
    append = Keyword.get(opts, :append_fn, &EventLog.append/3)
    fetch = Keyword.get(opts, :fetch_fn, &EventLog.fetch/2)
    recent = Keyword.get(opts, :recent_fn, &EventLog.recent/2)

    with {:ok, cur, _} <- fetch.(@curiosity_stream, @replay_window),
         {:ok, graded, _} <- fetch.(@stream, @replay_window) do
      done = final_jobs(graded, now, opts)
      events = Enum.reverse(cur)

      {grades, pending} =
        grade_all(
          events,
          fn job_id ->
            if MapSet.member?(done, job_id), do: [], else: recent.("job:#{job_id}", 500)
          end,
          now,
          opts
        )

      latest = graded |> latest_per_job() |> Map.new(&{&1["job_id"], &1})

      new =
        Enum.reject(grades, fn g ->
          prev = latest[g["job_id"]]

          MapSet.member?(done, g["job_id"]) or
            (prev != nil and prev["verdict"] == g["verdict"] and prev["effects"] == g["effects"])
        end)

      Enum.each(new, &append.(@stream, "trigger_graded", &1))

      {:ok, %{graded: length(new), pending: pending, already: MapSet.size(done)}}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  defp final_jobs(graded, now, opts) do
    horizon_s = opt(opts, :review_days, :trigger_grade_review_days, 7) * 86_400

    graded
    |> latest_per_job()
    |> Enum.filter(fn g ->
      g["verdict"] != "unreviewed" or
        case DateTime.from_iso8601(to_string(g["dispatched_at"])) do
          {:ok, t, _} -> DateTime.diff(now, t) >= horizon_s
          _ -> true
        end
    end)
    |> MapSet.new(& &1["job_id"])
  end

  defp latest_per_job(events) do
    events |> Enum.map(&payload/1) |> Enum.uniq_by(& &1["job_id"])
  end

  @spec summary(pos_integer()) :: {:ok, map()} | {:error, term()}
  def summary(days \\ 30) do
    case EventLog.fetch(@stream, @replay_window) do
      {:ok, events, _} -> {:ok, summarize(latest_per_job(events), days, DateTime.utc_now())}
      {:error, reason} -> {:error, reason}
    end
  end

  @doc false
  def summarize(grades, days, now) do
    cutoff = DateTime.add(now, -days * 86_400)

    rows =
      Enum.filter(grades, fn g ->
        case DateTime.from_iso8601(to_string(g["dispatched_at"])) do
          {:ok, t, _} -> DateTime.compare(t, cutoff) != :lt
          _ -> false
        end
      end)

    %{
      "days" => days,
      "overall" => tally(rows),
      "by_trigger" =>
        rows |> Enum.group_by(& &1["trigger"]) |> Map.new(fn {k, v} -> {k, tally(v)} end),
      "poor_reasons" =>
        rows
        |> Enum.filter(&(&1["verdict"] == "poor"))
        |> Enum.flat_map(
          &(List.wrap(&1["motivation_flags"]) ++
              List.wrap(get_in(&1, ["effects_evidence", "negatives"])))
        )
        |> Enum.frequencies()
    }
  end

  defp tally(rows) do
    f = Enum.frequencies_by(rows, & &1["verdict"])
    good = Map.get(f, "good", 0)
    poor = Map.get(f, "poor", 0)

    %{
      "n" => length(rows),
      "good" => good,
      "poor" => poor,
      "unreviewed" => Map.get(f, "unreviewed", 0),
      "ungradeable" => Map.get(f, "ungradeable", 0),
      "good_rate" => if(good + poor > 0, do: Float.round(good / (good + poor), 2), else: nil)
    }
  end

  defp payload(%{payload: p}) when is_map(p), do: p
  defp payload(_), do: %{}

  @doc false
  def at(%{at: %DateTime{} = t}), do: t
  def at(%{at: %NaiveDateTime{} = t}), do: DateTime.from_naive!(t, "Etc/UTC")

  def at(%{at: s}) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> DateTime.from_naive!(NaiveDateTime.from_iso8601!(s), "Etc/UTC")
    end
  end

  defp opt(opts, key, env, default),
    do: Keyword.get(opts, key, Application.get_env(:crane, env, default))
end
