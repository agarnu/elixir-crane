# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.DenialRecurrence do
  @moduledoc """
  Finds capability refusals that recur across separate jobs for the same actor and tool, and
  decides whether each recurring pair should be raised as a governance question. Refusals are
  read from the capability-denied stream, limited to live scope, and grouped by actor and
  tool. A pair is due only when it spans at least two jobs and at least 24 hours within a
  14-day window, and a raised pair is not raised again for 30 days. Each tick raises at most
  one due pair, either by recording an observation or, in enact mode, by creating a board item
  and a gap notice for the responsible principal. Every decision is appended to the
  denial-recurrence event stream, and a failure during a tick is logged and returned instead
  of being raised.
  - pairs/2 groups denial payloads into per-actor, per-tool occasions
  - due/3 applies the job count, span, and cooldown rules
  - tick/1 runs one evaluation and records its outcome
  - mode/0 reads :denial_recurrence_mode and accepts :off, :observe, or :enact, defaulting to
    :observe
  """

  require Logger

  alias Crane.EventLog

  @stream "governance:denial_recurrence"
  @min_jobs 2
  @min_span_h 24
  @window_days 14
  @cooldown_days 30
  @max_per_tick 1
  @read_rows 5_000
  @machinery ~w(gap-triage)

  def mode do
    case Application.get_env(:crane, :denial_recurrence_mode, :observe) do
      m when m in [:off, :observe, :enact] -> m
      _ -> :observe
    end
  end

  def stream, do: @stream

  def rule,
    do: %{
      min_jobs: @min_jobs,
      min_span_h: @min_span_h,
      window_days: @window_days,
      cooldown_days: @cooldown_days,
      max_per_tick: @max_per_tick
    }

  def pairs(payloads, now \\ DateTime.utc_now()) do
    cutoff = DateTime.add(now, -@window_days * 86_400, :second)

    payloads
    |> Enum.filter(&countable?/1)
    |> Enum.map(&Map.put(&1, "_at", parse_at(&1["at"])))
    |> Enum.filter(&(&1["_at"] && DateTime.compare(&1["_at"], cutoff) != :lt))
    |> Enum.group_by(&{&1["actor_id"], &1["tool"]})
    |> Enum.map(fn {{actor, tool}, rows} ->
      jobs =
        rows
        |> Enum.group_by(& &1["job_id"])
        |> Enum.map(fn {job, rs} -> {job, rs |> Enum.map(& &1["_at"]) |> Enum.min(DateTime)} end)
        |> Enum.sort_by(&elem(&1, 1), DateTime)

      ats = Enum.map(jobs, &elem(&1, 1))

      %{
        actor: actor,
        tool: tool,
        channels:
          rows
          |> Enum.map(& &1["channel"])
          |> Enum.reject(&is_nil/1)
          |> Enum.uniq()
          |> Enum.sort(),
        jobs: jobs,
        calls: length(rows),
        first_at: List.first(ats),
        last_at: List.last(ats)
      }
    end)
  end

  defp countable?(%{"scope" => "live", "actor_id" => a, "tool" => t, "job_id" => j})
       when is_binary(a) and is_binary(t) and is_binary(j),
       do: a not in @machinery

  defp countable?(_), do: false

  def due(pair, raised \\ %{}, now \\ DateTime.utc_now()) do
    span_h =
      if pair.first_at && pair.last_at,
        do: DateTime.diff(pair.last_at, pair.first_at) / 3600,
        else: 0

    last = if is_map(raised), do: Map.get(raised, key(pair))

    cond do
      not is_map(raised) ->
        {:not_due, "the raise memo could not be read: nobody is asked until it can be"}

      length(pair.jobs) < @min_jobs ->
        {:not_due, "#{length(pair.jobs)} job(s): a refusal inside one job is one occasion"}

      span_h < @min_span_h ->
        {:not_due,
         "#{length(pair.jobs)} jobs within #{Float.round(span_h, 2)} h: a burst is one occasion (needs >= #{@min_span_h} h)"}

      last && DateTime.diff(now, last) < @cooldown_days * 86_400 ->
        {:not_due, "raised #{DateTime.to_iso8601(last)}; not again within #{@cooldown_days} days"}

      true ->
        {:due, "#{length(pair.jobs)} jobs over #{Float.round(span_h / 24, 1)} days"}
    end
  end

  def key(%{actor: a, tool: t}), do: "#{a}|#{t}"

  def tick(opts \\ []) do
    mode = Keyword.get(opts, :mode, mode())

    if mode == :off do
      %{denial_recurrence: :off}
    else
      now = Keyword.get(opts, :now, DateTime.utc_now())
      raised = Keyword.get_lazy(opts, :raised, &raised/0)
      denials = Keyword.get_lazy(opts, :denials, &denials/0)

      due =
        denials
        |> pairs(now)
        |> Enum.map(&{&1, due(&1, raised, now)})
        |> Enum.filter(&match?({_, {:due, _}}, &1))
        |> Enum.sort_by(fn {p, _} -> {-length(p.jobs), key(p)} end)
        |> Enum.take(@max_per_tick)

      results = Enum.map(due, fn {p, {:due, why}} -> raise_pair(p, why, mode, opts) end)

      %{
        denial_recurrence_due: length(due),
        denial_recurrence_raised: Enum.count(results, &(&1 == :created))
      }
    end
  rescue
    e ->
      Logger.warning("[denial-recurrence] tick failed: #{Exception.message(e)}")
      %{denial_recurrence_error: Exception.message(e)}
  end

  defp raise_pair(p, why, mode, opts) do
    log = Keyword.get(opts, :log, EventLog)
    description = describe(p.tool, opts)
    facts = facts(p, why)

    if mode == :enact do
      board_fn = Keyword.get(opts, :board_fn, &Crane.AddressBoard.create/1)

      case board_fn.(item(p, why, description)) do
        {:ok, it} ->
          log.append(@stream, "denial_recurrence_raised", Map.put(facts, "board_id", it["id"]))

          Keyword.get(opts, :notice_fn, &Crane.Needs.GapNotice.notice/2).(
            %{
              kind: "permission",
              need: "#{p.tool} for #{p.actor}",
              key: "denial:" <> key(p),
              finding: "not_found",
              source: "capability_denied",
              detected_by: ["find_capability"],
              notified: [Crane.Principals.responsible()],
              disposition: "board:#{Crane.Principals.responsible()} (grant or don't, #{it["id"]})",
              detail: why
            },
            Keyword.get(opts, :notice_opts, [])
          )

          :created

        other ->
          log.append(
            @stream,
            "denial_recurrence_failed",
            Map.put(facts, "why", inspect(other, limit: 6))
          )

          :failed
      end
    else
      log.append(@stream, "denial_recurrence_observed", facts)
      :observed
    end
  end

  defp facts(p, why) do
    %{
      "pair" => key(p),
      "at" => DateTime.to_iso8601(DateTime.utc_now()),
      "actor" => p.actor,
      "tool" => p.tool,
      "channels" => p.channels,
      "jobs" =>
        Enum.map(p.jobs, fn {j, at} -> %{"job_id" => j, "at" => DateTime.to_iso8601(at)} end),
      "calls" => p.calls,
      "why" => why,
      "rule" => rule() |> Map.new(fn {k, v} -> {to_string(k), v} end)
    }
  end

  @doc false
  def item(p, why, description) do
    jobs =
      Enum.map_join(p.jobs, ", ", fn {j, at} ->
        "#{j} (#{Calendar.strftime(at, "%Y-%m-%d %H:%MZ")})"
      end)

    %{
      "title" =>
        "Grant or don't: #{p.actor} was refused #{p.tool} in #{length(p.jobs)} jobs"
        |> String.slice(0, 200),
      "role" => "actor",
      "addressee" => Crane.Principals.responsible(),
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => "denial-recurrence:" <> key(p),
      "context" =>
        "find_capability refused #{p.tool} to #{p.actor} on channel(s) #{Enum.join(p.channels, ", ")}: #{p.calls} call(s) in #{length(p.jobs)} jobs, #{why}. " <>
          "Jobs: #{jobs}. Each refusal already told the asker the mandate route. " <>
          "What #{p.tool} does (its registry description): #{String.slice(to_string(description || "(none)"), 0, 600)}",
      "next_step" =>
        "Decide whether #{p.actor} should hold #{p.tool} (a soul/channel edit or a standing grant) or not. " <>
          "No answer means no grant: nothing changes by waiting, and this pair is not raised again for #{@cooldown_days} days.",
      "tags" => ["crane", "denial-recurrence", "governance"]
    }
  end

  defp describe(tool, opts) do
    Keyword.get(opts, :describe_fn, fn t ->
      with mod when not is_nil(mod) <- Crane.ExpertiseDirectoryServer.resolve_tool_module(t),
           true <- Code.ensure_loaded?(mod) and function_exported?(mod, :describe, 0) do
        mod.describe()[:description]
      else
        _ -> nil
      end
    end).(tool)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  def raised do
    for %{type: t, payload: %{"pair" => k} = p} = ev <- EventLog.recent(@stream, 500),
        t in ["denial_recurrence_raised", "denial_recurrence_observed"],
        at <- [parse_at(p["at"]) || ev_at(ev)],
        at != nil,
        reduce: %{} do
      acc -> Map.update(acc, k, at, &if(DateTime.compare(at, &1) == :gt, do: at, else: &1))
    end
  rescue
    e ->
      Crane.FailSoft.record("denial_recurrence.raised", e)
      :all_recent
  end

  defp denials do
    for %{type: "capability_denied", payload: p} <-
          EventLog.recent(Crane.Needs.SpawnPolicy.capability_stream(), @read_rows),
        do: p
  rescue
    e ->
      Crane.FailSoft.record("denial_recurrence.denials", e)
      []
  end

  defp ev_at(%{inserted_at: %DateTime{} = t}), do: t
  defp ev_at(%{at: %DateTime{} = t}), do: t
  defp ev_at(_), do: nil

  defp parse_at(%DateTime{} = t), do: t

  defp parse_at(s) when is_binary(s) do
    case DateTime.from_iso8601(s) do
      {:ok, t, _} -> t
      _ -> nil
    end
  end

  defp parse_at(_), do: nil
end
