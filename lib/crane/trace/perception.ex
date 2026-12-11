# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Trace.Perception do
  @moduledoc """
  Builds the per-step view of open traces that an actor sees while a job runs. observe/4 finds
  the traces near the actor in the job's payload, emits a trace_perceived event when the set
  of shown traces changes for that job (tracked in an ETS table), and returns a one-line
  summary when line display is enabled. Errors are recorded through Crane.FailSoft and yield
  nil, so perception never breaks the calling step.
  - observe/4: returns the summary line or nil and emits the perception event.
  - near/3: filters open traces by probe, addressee, claim, and prior attempts, ranks them by
    stimulus, and returns up to 3 shown traces plus the total count.
  - reasons/3: lists why a trace is near the actor (lineage, conversation, plane, interest,
    addressed, neighbour, closer_tier).
  - context/4: builds the actor context from the soul, lineage, and payload fields.
  - line/4: formats shown traces as a single summary line.
  """

  alias Crane.Trace
  alias Crane.Trace.Router

  @max_shown 3
  @addressee_only ~w(routine self_review)

  def max_shown, do: @max_shown

  @spec observe(String.t(), map(), non_neg_integer(), keyword()) :: String.t() | nil
  def observe(job_id, payload, step, opts \\ []) do
    mode = Keyword.get(opts, :mode, Trace.mode())

    with true <- mode != :off,
         actor when is_binary(actor) and actor != "" <- actor_id(payload),
         traces when traces != [] <- Keyword.get_lazy(opts, :traces, &Router.list_open/0) do
      now = Keyword.get(opts, :now, DateTime.utc_now())
      ctx = context(job_id, actor, payload, opts)
      {shown, total} = near(traces, ctx, now)

      enact? =
        mode == :enact or
          Keyword.get_lazy(opts, :enacted, fn -> Trace.enacted_on?(ctx.channel) end)

      case shown do
        [] ->
          nil

        _ ->
          ids = Enum.map(shown, & &1.trace.id)

          if changed?(job_id, ids) do
            Keyword.get(opts, :emit, &default_emit/2).("trace_perceived", %{
              job_id: job_id,
              actor: actor,
              step: step,
              channel: payload[:channel] || payload["channel"],
              shown:
                Enum.map(
                  shown,
                  &%{
                    id: &1.trace.id,
                    kind: &1.trace.kind,
                    key: &1.trace.key,
                    reasons: &1.reasons,
                    s: &1.s
                  }
                ),
              total_near: total,
              cut: total > length(shown),
              max_shown: @max_shown,
              probe: ctx.probe,
              mode: to_string(mode),
              line_shown: enact?,
              closer_view: ctx.closer_view
            })
          end

          if enact?, do: line(shown, total, now, actor), else: nil
      end
    else
      _ -> nil
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_perception.observe", e)
      nil
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_perception.observe", {:exit, reason})
      nil
  end

  @spec near([Trace.t()], map(), DateTime.t()) :: {[map()], non_neg_integer()}
  def near(traces, ctx, now \\ DateTime.utc_now()) do
    scored =
      traces
      |> Enum.filter(&(&1.probe == ctx.probe))
      |> Enum.reject(&(&1.kind in @addressee_only and ctx.actor not in &1.candidates))
      |> Enum.reject(&held_by_other?(&1, ctx.actor, now))
      |> Enum.reject(&attempted_by?(&1, ctx.actor))
      |> Enum.map(fn t ->
        s = Trace.stimulus(t, now)
        %{trace: t, reasons: reasons(t, ctx, s), s: s}
      end)
      |> Enum.filter(&(&1.reasons != []))
      |> Enum.sort_by(&{-&1.s, &1.trace.opened_at})

    {Enum.take(scored, @max_shown), length(scored)}
  end

  def reasons(trace, ctx, s \\ nil) do
    [
      {:lineage, is_binary(ctx.lineage_root) and trace.lineage_root == ctx.lineage_root},
      {:conversation,
       is_binary(ctx.conversation_id) and trace.conversation_id == ctx.conversation_id},
      {:plane, is_binary(ctx.plane) and trace.plane == ctx.plane},
      {:interest, Trace.interested?(ctx.interests, trace.kind)},
      {:addressed, ctx.actor in trace.candidates},
      {:neighbour, is_binary(trace.written_by) and trace.written_by in ctx.neighbourhood},
      {:closer_tier,
       Map.get(ctx, :closer_view, false) == true and is_number(s) and
         Trace.fires?(s, Trace.theta_seed(:closer)) and trace.claimed_by == nil}
    ]
    |> Enum.filter(&elem(&1, 1))
    |> Enum.map(&elem(&1, 0))
  end

  defp held_by_other?(trace, actor, now),
    do: Trace.claimed?(trace, now) and trace.claimed_by != actor

  defp attempted_by?(trace, actor) do
    Enum.any?(trace.attempted, fn
      %{actor: a} -> a == actor
      %{"actor" => a} -> a == actor
      _ -> false
    end)
  end

  def context(job_id, actor, payload, opts \\ []) do
    soul = Keyword.get(opts, :soul_fn, &safe_soul/1).(actor)
    lineage = Keyword.get(opts, :lineage_fn, &safe_lineage/1).(job_id)

    channel = payload[:channel] || payload["channel"]

    %{
      actor: actor,
      channel: channel && to_string(channel),
      lineage_root: List.last(lineage) || job_id,
      conversation_id: payload[:conversation_id] || payload["conversation_id"],
      plane: payload[:plane_id] || payload["plane_id"],
      interests: Trace.interests(soul),
      neighbourhood:
        (Trace.field(soul, :neighborhood) || []) |> List.wrap() |> Enum.map(&to_string/1),
      probe: Keyword.get(opts, :probe_fn, &safe_probe?/1).(job_id),
      closer_view: Keyword.get_lazy(opts, :closer_view, fn -> Trace.closer_view?(channel) end)
    }
  end

  def line(shown, total, now \\ DateTime.utc_now(), actor \\ nil) do
    items =
      Enum.map_join(shown, " · ", fn %{trace: t} ->
        waiting = if t.waiting_on == [], do: "", else: ", #{length(t.waiting_on)} node(s) waiting"

        mine =
          if is_binary(actor) and t.status == "claimed" and t.claimed_by == actor,
            do: ", yours",
            else: ""

        "#{t.kind} \"#{short(t.text || t.key)}\" (#{age(t, now)}#{waiting}#{mine}, #{t.id})"
      end)

    more = if total > length(shown), do: " (#{total - length(shown)} more)", else: ""
    "[traces] #{total} open near you#{more}: #{items} — claim_trace trace=<id> to take one"
  end

  defp short(text) when is_binary(text) do
    if String.length(text) > 60, do: String.slice(text, 0, 60) <> "…", else: text
  end

  defp age(trace, now) do
    h = Trace.open_hours(trace, now)

    cond do
      h >= 48 -> "#{Float.round(h / 24, 0) |> trunc()} d"
      h >= 1 -> "#{trunc(h)} h"
      true -> "#{trunc(h * 60)} min"
    end
  end

  defp changed?(job_id, ids) do
    table = Router.perceived_table()

    case :ets.lookup(table, job_id) do
      [{_, ^ids}] ->
        false

      _ ->
        :ets.insert(table, {job_id, ids})
        true
    end
  rescue
    e ->
      Crane.FailSoft.record("trace_perception.changed", e)
      true
  end

  defp actor_id(payload) when is_map(payload), do: payload[:actor_id] || payload["actor_id"]
  defp actor_id(_), do: nil

  defp safe_soul(actor) do
    Crane.ExpertiseDirectoryServer.get_soul(actor)
  rescue
    _ -> nil
  catch
    :exit, _ -> nil
  end

  defp safe_lineage(job_id) do
    Crane.WorkRegistry.lineage_of(job_id)
  rescue
    e ->
      Crane.FailSoft.record("trace_perception.lineage", e)
      []
  catch
    :exit, reason ->
      Crane.FailSoft.record("trace_perception.lineage", {:exit, reason})
      []
  end

  defp safe_probe?(job_id) do
    not Crane.Context.Provenance.counts_job?(job_id, :demand)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp default_emit(type, payload) do
    Crane.EventLog.append(Trace.stream(), type, Crane.JsonSafe.sanitize(payload))
  end
end
