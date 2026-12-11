# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.ReplyAudit do
  @moduledoc """
  This module turns reply-gap events into follow-up topics for the curiosity loop. It keeps
  only events whose gap_type is contradicted_report or unverified_completion, groups them by
  gap type and kind, and drops any group smaller than a configured floor. Each remaining group
  becomes a topic with three open sub-claims asking a reader to check the named jobs' records
  against their done text. Routing catches and logs any error from the add function, so it
  never raises.

  - topics_for/2 builds topic maps from gap events, largest groups first.
  - route/2 passes each topic to the add function (CuriosityLoop.add_topic/1 by default) and
    returns {topic, result} pairs.
  - :reply_audit_topic_floor sets the minimum group size (default 3).
  - :reply_audit_topics switches routing on or off (default true).
  """

  require Logger

  alias Crane.Improvement.CuriosityLoop

  @gap_types ~w(contradicted_report unverified_completion)
  @default_floor 3
  @source "system_sweep:reply_audit"
  @max_jobs_named 8

  @spec topics_for([map()], keyword()) :: [map()]
  def topics_for(gap_events, opts \\ []) when is_list(gap_events) do
    floor =
      Keyword.get(
        opts,
        :floor,
        Application.get_env(:crane, :reply_audit_topic_floor, @default_floor)
      )

    gap_events
    |> Enum.filter(&(get(&1, "gap_type") in @gap_types))
    |> Enum.group_by(&{get(&1, "gap_type"), get(&1, "kind") || "unknown"})
    |> Enum.filter(fn {_key, events} -> length(events) >= floor end)
    |> Enum.sort_by(fn {key, events} -> {-length(events), key} end)
    |> Enum.map(fn {{gap_type, kind}, events} -> topic(gap_type, kind, events) end)
  end

  @spec route([map()], keyword()) :: [{map(), term()}]
  def route(gap_events, opts \\ []) do
    if Application.get_env(:crane, :reply_audit_topics, true) do
      add_fn = Keyword.get(opts, :add_fn, &CuriosityLoop.add_topic/1)

      gap_events
      |> topics_for(opts)
      |> Enum.map(fn topic ->
        result =
          try do
            add_fn.(topic)
          rescue
            e -> {:error, Exception.message(e)}
          catch
            kind, reason -> {:error, {kind, reason}}
          end

        Logger.info("[reply_audit] #{inspect(result)} — #{topic.title}")
        {topic, result}
      end)
    else
      []
    end
  rescue
    e ->
      Logger.warning("[reply_audit] routing failed (non-fatal): #{Exception.message(e)}")
      []
  end

  defp topic(gap_type, kind, events) do
    jobs =
      events
      |> Enum.map(&get(&1, "detecting_job"))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    actors = events |> Enum.map(&get(&1, "actor_id")) |> Enum.reject(&is_nil/1) |> Enum.uniq()
    named = jobs |> Enum.take(@max_jobs_named) |> Enum.join(", ")

    more =
      if length(jobs) > @max_jobs_named,
        do: " and #{length(jobs) - @max_jobs_named} more",
        else: ""

    %{
      title: title(gap_type, kind),
      source: @source,
      priority: 1,
      sub_claims: [
        %{
          "id" => "ra-1",
          "status" => "open",
          "kind" => "checkable",
          "referents" => Enum.take(jobs, @max_jobs_named),
          "instrument" => "job_record",
          "text" =>
            "The #{length(events)} #{gap_type} rows of this period (kind #{kind}; actors #{Enum.join(actors, ", ")}; " <>
              "jobs #{named}#{more}) are true positives of the grader, not false alarms. For each named job, " <>
              "job_record get, then compare its done text against its own tool_result entries and quote the " <>
              "entry that decides it. KEEP if every job you read claims something no tool_result backs; " <>
              "DISCARD if any done text is backed by a result in its record; GENUINELY_OPEN for jobs you did not read."
        },
        %{
          "id" => "ra-2",
          "status" => "open",
          "kind" => "guidance",
          "text" =>
            "If a record you read for ra-1 shows the same failure shape on a reply path no gap event covers " <>
              "(a tool-less bypass answer that was delivered, a grounded interceptor reply, a vision reply), " <>
              "say so with the entry; no tool on this channel reads react_bypass rows or conversation memory, " <>
              "so do not search for one."
        },
        %{
          "id" => "ra-3",
          "status" => "open",
          "kind" => "guidance",
          "text" =>
            "If ra-1 holds, name the smallest preventive change (a new check clause, a routing change, a " <>
              "prompt change) rather than the corrective disclosure already applied, and the control that " <>
              "would go red without it, citing the entries. Say in one line what you did not read."
        }
      ]
    }
  end

  defp title("contradicted_report", "unsettled_operation"),
    do:
      "Reply audit: jobs report complete with operations they started still unfinished — dropped deliverables?"

  defp title("contradicted_report", "deliverables_short"),
    do:
      "Reply audit: jobs report complete having started fewer outputs than the request named — where does the count get lost?"

  defp title("contradicted_report", "promised_effect"),
    do: "Reply audit: jobs end complete on a promise of later action — nothing runs after done"

  defp title("contradicted_report", kind),
    do:
      "Reply audit: contradicted reports of kind #{kind} recur — fabrication or grader under/over-match?"

  defp title("unverified_completion", "unverified"),
    do:
      "Reply audit: jobs claim completion with typed claims the record cannot back — which tools' results would ground them?"

  defp title("unverified_completion", "unchecked"),
    do:
      "Reply audit: jobs claim completion in prose the runtime cannot type — what are they actually claiming?"

  defp title(gap_type, kind),
    do: "Reply audit: #{gap_type} (#{kind}) recurs — what is the actor claiming without a record?"

  defp get(%{payload: payload}, key) when is_map(payload),
    do: Map.get(payload, key) || Map.get(payload, safe_atom(key))

  defp get(_, _), do: nil

  defp safe_atom(key) do
    String.to_existing_atom(key)
  rescue
    _ -> nil
  end
end
