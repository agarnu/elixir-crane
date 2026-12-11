# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.OpenProblems do
  @moduledoc """
  Builds the list of open problems crane has recorded, derived from its own records. It draws
  two kinds of entries: unresolved checkable sub-claims from curiosity topics, and gap entries
  from spawn-proposal triage events whose remedy is naming, tool_gap, staffing, or role_gap.
  Each entry carries the blocker recorded for it, if any, and the jobs tried so far. across/0
  reads the recent event streams and reports any stream that could not be read, and render/1
  produces a plain-text list per domain with explained entries first and each group newest
  first, capped per domain.
  - curiosity/2 derives entries from topics and cycle reviews.
  - gap_triage/1 derives entries from triage payloads.
  - summary/1 counts explained and unexplained entries per domain.
  - shown_across/1 returns the entries that render would display.
  """

  alias Crane.Improvement.CuriosityLoop
  alias Crane.EventLog
  @render_per_domain 6
  @blocker_shown 220
  @replay_window 10_000

  def shape_keys, do: ~w(domain subject id question status blocker tried said since)a

  def curiosity(topics, reviews \\ [])
  def curiosity(topics, reviews) when is_map(topics), do: curiosity(Map.values(topics), reviews)

  def curiosity(topics, reviews) when is_list(topics) do
    by_job = Enum.group_by(List.wrap(reviews), & &1["job_id"])

    for t <- topics,
        topic_on_surface?(t),
        c <- List.wrap(t["sub_claims"]),
        c["kind"] in [nil, "checkable"],
        open_claim?(c, t) do
      undecided = c["undecided"] |> List.wrap() |> Enum.filter(&is_map/1)
      newest = List.first(undecided)
      tried = undecided |> Enum.map(& &1["job_id"]) |> Enum.filter(&is_binary/1)
      tried = Enum.uniq(tried ++ List.wrap(t["job_ids"]))

      said =
        for j <- tried, r <- Map.get(by_job, j, []) do
          %{by: r["by"], grade: r["grade"], note: r["note"], job_id: j}
        end

      %{
        domain: "curiosity",
        subject: t["title"],
        topic_id: t["topic_id"],
        id: c["id"],
        question: c["text"],
        status: c["status"] || "open",
        blocker: newest && newest["text"],
        blocker_job: newest && newest["job_id"],
        tried: tried,
        cycles: t["dispatch_count"] || 0,
        said: said,
        since: t["added_at"],
        referents: List.wrap(c["referents"]),
        instrument: c["instrument"]
      }
    end
  end

  defp open_claim?(c, t) do
    c["status"] == "genuinely_open" or
      (c["status"] in [nil, "open"] and (t["dispatch_count"] || 0) > 0)
  end

  defp topic_on_surface?(t) do
    case t["status"] do
      s when s in [nil, "open"] ->
        true

      "resolved" ->
        Enum.any?(
          List.wrap(t["sub_claims"]),
          &(is_map(&1) and &1["kind"] in [nil, "checkable"] and &1["status"] == "genuinely_open")
        )

      _ ->
        false
    end
  end

  @gap_open_remedies ~w(naming tool_gap staffing role_gap)

  def gap_triage(payloads) when is_list(payloads) do
    payloads
    |> Enum.filter(&(is_map(&1) and is_binary(&1["key"]) and &1["remedy"] in @gap_open_remedies))
    |> Enum.uniq_by(& &1["key"])
    |> Enum.map(fn v ->
      missing = v["missing"]
      reason = v["reason"]

      blocker =
        cond do
          is_binary(reason) and reason != "" and is_binary(missing) and missing != "" ->
            "#{reason} (missing: #{missing})"

          is_binary(reason) and reason != "" ->
            reason

          is_binary(missing) and missing != "" ->
            "missing: #{missing}"

          true ->
            nil
        end

      tried =
        ([v["job_id"]] ++
           List.wrap(v["cited_record_jobs"]) ++
           for(%{"job" => j} <- List.wrap(v["evidence"]), do: j))
        |> Enum.filter(&is_binary/1)
        |> Enum.uniq()

      %{
        domain: "gap-triage",
        subject: v["key"],
        id: v["key"],
        question:
          "#{v["need"] || v["key"]}" <>
            if(v["holder"] in [nil, ""], do: "", else: " — held by #{v["holder"]}"),
        status: v["remedy"],
        blocker: blocker,
        tried: tried,
        said: [],
        since: v["at"],
        job_id: v["job_id"],
        missing: missing
      }
    end)
  end

  def gap_triage(_), do: []

  def summary(entries) do
    entries
    |> Enum.group_by(& &1.domain)
    |> Map.new(fn {d, es} ->
      {d,
       %{
         entries: length(es),
         explained: Enum.count(es, &is_binary(&1.blocker)),
         unexplained: Enum.count(es, &is_nil(&1.blocker))
       }}
    end)
  end

  def across do
    {cur, cur_err} =
      try do
        events = EventLog.recent(CuriosityLoop.stream(), @replay_window)
        topics = CuriosityLoop.reconstruct_topics(events)
        reviews = for %{type: "cycle_reviewed", payload: p} <- events, do: p
        {curiosity(topics, reviews), nil}
      rescue
        e -> {[], Exception.message(e)}
      end

    {gt, gt_err} =
      try do
        payloads =
          for %{type: "gap_triaged", payload: p} <-
                EventLog.recent(Crane.Governance.SpawnProposal.Triage.stream(), @replay_window),
              do: p

        {gap_triage(payloads), nil}
      rescue
        e -> {[], Exception.message(e)}
      end

    entries = cur ++ gt

    %{
      entries: entries,
      summary: summary(entries),
      unavailable:
        Enum.reject(
          [
            cur_err && "curiosity: #{cur_err}",
            gt_err && "gap-triage: #{gt_err}"
          ],
          &(!&1)
        )
    }
  end

  def render(%{entries: entries} = r) do
    by_domain = Enum.group_by(entries, & &1.domain)

    blocks =
      for {domain, es} <- Enum.sort(by_domain) do
        shown = pick_shown(es)
        hidden = length(es) - length(shown)

        lines =
          Enum.map(shown, fn e ->
            blocker =
              case e.blocker do
                nil ->
                  "no record of what would decide it"

                b when byte_size(b) > @blocker_shown ->
                  "would be decided by: " <> String.slice(b, 0, @blocker_shown) <> "…"

                b ->
                  "would be decided by: " <> b
              end

            "- [#{e.status}] #{e.subject} — #{e.id}: #{clip(e.question, 160)} (#{blocker}; tried #{length(e.tried)})"
          end)

        tail = if hidden > 0, do: ["  (+#{hidden} more in this domain)"], else: []
        Enum.join(["#{domain}:" | lines ++ tail], "\n")
      end

    unavailable = for u <- Map.get(r, :unavailable, []), do: "(not read: #{u})"

    header =
      "OPEN PROBLEMS crane has recorded (derived from its own records; " <>
        "per domain the explained ones first, each group newest first):"

    Enum.join([header | blocks ++ unavailable], "\n")
  end

  def render(_), do: render(across())

  def shown(es) when is_list(es), do: pick_shown(es)

  def shown_across(%{entries: entries}) do
    entries
    |> Enum.group_by(& &1.domain)
    |> Enum.sort()
    |> Enum.flat_map(fn {_domain, es} -> pick_shown(es) end)
  end

  defp pick_shown(es) do
    newest_first = fn list -> Enum.sort_by(list, &(&1.since || ""), :desc) end
    {explained, unexplained} = Enum.split_with(es, &(&1.blocker != nil))
    half = div(@render_per_domain, 2)
    ex_budget = max(half, @render_per_domain - length(unexplained))
    ex = explained |> newest_first.() |> Enum.take(ex_budget)
    un = unexplained |> newest_first.() |> Enum.take(@render_per_domain - length(ex))
    ex ++ un
  end

  defp clip(nil, _), do: ""
  defp clip(s, n) when byte_size(s) > n, do: String.slice(s, 0, n) <> "…"
  defp clip(s, _), do: s
end
