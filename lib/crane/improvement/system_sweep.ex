# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.SystemSweep do
  @moduledoc """
  Runs the periodic improvement sweep. It reads recent gap, governance, tool-usage,
  tool-failure and credibility events from the event log, derives unresolved gaps, systemic
  patterns, credibility alerts, version instability and unused tools, and appends a sweep
  report to the sweep stream. Proposals from these findings are submitted as escalations
  through the address board bridge, and systemic tool failures are written to the systemic
  stream and opened as traces. A GenServer schedules sweeps by interval and runs an early
  check every hour that triggers a sweep when enough gap events have accumulated since the
  last one, then runs a tick cycle.
  - run_sweep/0 runs a sweep on demand and waits for it to finish.
  - last_sweep_at/0 returns the time of the most recent sweep.
  - The interval_hours and early_trigger_count options, or matching application config, set
    sweep cadence and the early-trigger threshold.
  - analyze_tool_usage/0 and /2 find tools visible to an actor but never invoked in the recent
    usage window.
  - detect_systemic_patterns/1 groups tool failures by tool and failure class and keeps those
    affecting at least three actors.
  """

  use GenServer
  require Logger

  alias Crane.EventLog
  alias Crane.Improvement.AddressBoardBridge
  alias Crane.Improvement.SweepEscalationCloser

  @stream "improvement:sweep"
  @gaps_stream "improvement:gaps"
  @systemic_stream "improvement:systemic"
  @governance_stream "governance:ledger"
  @tool_usage_stream "improvement:tool_usage"
  @tool_failure_stream "improvement:tool_failures"
  @tool_usage_window 1000
  @systemic_actor_threshold 3
  @early_check_ms :timer.hours(1)

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def run_sweep, do: GenServer.call(__MODULE__, :run_sweep, :timer.seconds(30))

  def last_sweep_at, do: GenServer.call(__MODULE__, :last_sweep_at)

  @impl true
  def init(opts) do
    interval_hours =
      Keyword.get(
        opts,
        :interval_hours,
        Application.get_env(:crane, :improvement_sweep_interval_hours, 168)
      )

    early_trigger =
      Keyword.get(
        opts,
        :early_trigger_count,
        Application.get_env(:crane, :improvement_sweep_early_trigger_count, 10)
      )

    state = %{
      last_sweep_at: nil,
      interval_ms: interval_hours * 3_600_000,
      early_trigger_count: early_trigger,
      tick_marks: Crane.Improvement.SweepTicks.replay_marks()
    }

    state = replay_last_sweep(state)

    schedule_sweep(state)
    schedule_early_check()

    Logger.info("[system_sweep] started, last sweep: #{inspect(state.last_sweep_at)}")

    {:ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    state = do_sweep(state)
    schedule_sweep(state)
    {:noreply, state}
  end

  def handle_info(:early_check, state) do
    state = maybe_early_sweep(state)
    {_record, marks} = Crane.Improvement.SweepTicks.run_cycle(state.tick_marks)
    schedule_early_check()
    {:noreply, %{state | tick_marks: marks}}
  end

  @impl true
  def handle_call(:run_sweep, _from, state) do
    state = do_sweep(state)
    {:reply, :ok, state}
  end

  def handle_call(:last_sweep_at, _from, state) do
    {:reply, state.last_sweep_at, state}
  end

  defp replay_last_sweep(state) do
    case EventLog.recent(@stream, 1) do
      [%{at: at} | _] -> %{state | last_sweep_at: at}
      _ -> state
    end
  end

  defp schedule_sweep(state) do
    delay =
      case state.last_sweep_at do
        nil ->
          state.interval_ms

        last ->
          elapsed = DateTime.diff(DateTime.utc_now(), last, :millisecond)
          max(state.interval_ms - elapsed, 0)
      end

    Process.send_after(self(), :sweep, delay)
  end

  defp schedule_early_check do
    Process.send_after(self(), :early_check, @early_check_ms)
  end

  defp maybe_early_sweep(state) do
    gap_events = events_since(state.last_sweep_at, @gaps_stream)

    if length(gap_events) >= state.early_trigger_count do
      Logger.info(
        "[system_sweep] early trigger: #{length(gap_events)} gap events since last sweep"
      )

      do_sweep(state)
    else
      state
    end
  end

  defp do_sweep(state) do
    now = DateTime.utc_now()
    gap_events = events_since(state.last_sweep_at, @gaps_stream)
    gap_analysis = analyze_gaps(gap_events)
    reply_audit_topics = Crane.Improvement.ReplyAudit.route(gap_events)

    conversation_audit_topics =
      Crane.Improvement.ConversationAudit.route(since: state.last_sweep_at)

    connector_error_topics = Crane.Improvement.ConnectorErrorAudit.route()
    systemic_events = events_since(state.last_sweep_at, @systemic_stream)
    detect_and_emit_systemic_failures(state.last_sweep_at)
    governance_events = events_since(state.last_sweep_at, @governance_stream)
    _rejected = rejected_decisions(governance_events)
    credibility_alerts = check_credibility(gap_events)
    version_instability = check_version_instability(governance_events)
    {visibility, usage_events} = tool_usage_inputs()
    unused_tools = analyze_tool_usage(visibility, usage_events)

    proposed_actions =
      build_proposals(
        gap_analysis,
        systemic_events,
        credibility_alerts,
        version_instability,
        unused_tools
      )

    sweep_id = "sweep-#{Date.to_iso8601(DateTime.to_date(now))}"

    report = %{
      sweep_id: sweep_id,
      period: %{from: state.last_sweep_at, to: now},
      gaps_reviewed: length(gap_events),
      systemic_patterns: gap_analysis.systemic_patterns,
      unresolved_gaps: gap_analysis.unresolved_gaps,
      credibility_alerts: credibility_alerts,
      version_instability: version_instability,
      unused_tools: unused_tools,
      proposed_actions: proposed_actions,
      reply_audit_topics:
        Enum.map(reply_audit_topics, fn {t, r} -> %{title: t.title, result: inspect(r)} end),
      conversation_audit_topics:
        Enum.map(conversation_audit_topics, fn {t, r} -> %{title: t.title, result: inspect(r)} end),
      connector_error_topics:
        Enum.map(connector_error_topics, fn {t, r} -> %{title: t.title, result: inspect(r)} end)
    }

    EventLog.append(@stream, "sweep_completed", report)
    submit_governance_proposals(proposed_actions, sweep_id)

    SweepEscalationCloser.run(
      SweepEscalationCloser.observation(now, sweep_id, visibility, usage_events, unused_tools)
    )

    Logger.info(
      "[system_sweep] #{sweep_id}: #{length(gap_events)} gaps reviewed, " <>
        "#{length(proposed_actions)} proposals"
    )

    %{state | last_sweep_at: now}
  end

  defp events_since(nil, stream), do: EventLog.recent(stream, 200)

  defp events_since(since, stream) do
    EventLog.recent(stream, 200)
    |> Enum.filter(fn e -> DateTime.compare(e.at, since) == :gt end)
  end

  @doc false
  def analyze_gaps(gap_events) do
    by_actor =
      Enum.group_by(gap_events, fn e ->
        payload_get(e, "actor_id", "unknown")
      end)

    concentrated_actors =
      for {actor_id, events} <- by_actor,
          length(events) > 2,
          do: %{actor_id: actor_id, count: length(events)}

    by_type =
      Enum.group_by(gap_events, fn e ->
        payload_get(e, "gap_type", "unknown")
      end)

    systemic_patterns =
      for {gap_type, events} <- by_type,
          actors =
            events
            |> Enum.map(&payload_get(&1, "actor_id", "unknown"))
            |> Enum.uniq(),
          length(actors) > 2,
          do: %{
            pattern: gap_type,
            affected_actors: actors,
            recommendation: :batch_patch,
            confidence: :high
          }

    patch_events = EventLog.recent("improvement:patch_proposed", 200)

    patched_gap_ids =
      MapSet.new(Enum.map(patch_events, fn e -> payload_get(e, "gap_id", nil) end))

    unresolved_gaps =
      for {actor_id, events} <- by_actor,
          unresolved =
            Enum.reject(events, fn e ->
              MapSet.member?(patched_gap_ids, to_string(e[:id]))
            end),
          unresolved != [],
          do: %{
            actor_id: actor_id,
            gap_count: length(unresolved),
            oldest:
              unresolved
              |> Enum.map(& &1.at)
              |> Enum.min(DateTime, fn -> DateTime.utc_now() end),
            recommendation: if(length(unresolved) > 3, do: :research_session, else: :review)
          }

    %{
      concentrated_actors: concentrated_actors,
      systemic_patterns: systemic_patterns,
      unresolved_gaps: unresolved_gaps
    }
  end

  @doc false
  def rejected_decisions(governance_events) do
    Enum.filter(governance_events, fn e ->
      e.type == "decision_resolved" &&
        payload_get(e, "status") == "rejected"
    end)
  end

  @doc false
  def check_credibility(gap_events) do
    actors =
      try do
        Crane.ExpertiseDirectoryServer.list_actors()
      rescue
        e ->
          Crane.FailSoft.record("system_sweep.check_credibility", e)
          []
      end

    gap_actor_ids =
      gap_events
      |> Enum.map(fn e -> payload_get(e, "actor_id") end)
      |> MapSet.new()

    for %{id: actor_id} <- actors,
        creds <- [safe_get_all_credibility(actor_id)],
        {domain, score} <- creds,
        is_number(score) and score < 0.3,
        do: %{
          actor_id: actor_id,
          domain: domain,
          score: score,
          has_gap_events: MapSet.member?(gap_actor_ids, actor_id),
          recommendation: :soul_review
        }
  end

  defp safe_get_all_credibility(actor_id) do
    try do
      Crane.ExpertiseDirectoryServer.get_all_credibility(actor_id)
    rescue
      e ->
        Crane.FailSoft.record("system_sweep.safe_get_all_credibility", e)
        %{}
    end
  end

  @doc false
  def check_version_instability(governance_events) do
    enacted =
      Enum.filter(governance_events, fn e -> e.type == "decision_enacted" end)

    promotes =
      enacted
      |> Enum.filter(fn e ->
        payload_get(e, "decision_type") in ["actor_promote", ":actor_promote"]
      end)
      |> Enum.map(fn e -> payload_get(e, "subject") |> extract_actor_id() end)
      |> MapSet.new()

    demotes =
      enacted
      |> Enum.filter(fn e ->
        payload_get(e, "decision_type") in ["actor_demote", ":actor_demote"]
      end)
      |> Enum.map(fn e -> payload_get(e, "subject") |> extract_actor_id() end)
      |> MapSet.new()

    MapSet.intersection(promotes, demotes)
    |> MapSet.delete(nil)
    |> MapSet.to_list()
    |> Enum.map(fn actor_id ->
      %{actor_id: actor_id, pattern: :promote_then_demote}
    end)
  end

  defp extract_actor_id(%{"actor_id" => id}), do: id
  defp extract_actor_id(id) when is_binary(id), do: id
  defp extract_actor_id(_), do: nil

  @spec analyze_tool_usage() :: [%{actor_id: String.t(), tool_name: String.t()}]
  def analyze_tool_usage do
    {actor_tool_visibility, usage_events} = tool_usage_inputs()
    analyze_tool_usage(actor_tool_visibility, usage_events)
  end

  defp tool_usage_inputs do
    actors =
      try do
        Crane.ExpertiseDirectoryServer.list_actors()
      rescue
        e ->
          Crane.FailSoft.record("system_sweep.tool_usage_inputs", e)
          []
      end

    actor_tool_visibility =
      for %{id: actor_id} <- actors do
        %{actor_id: actor_id, tools: safe_describe_for_actor(actor_id)}
      end

    {actor_tool_visibility, EventLog.recent(@tool_usage_stream, @tool_usage_window)}
  end

  @spec analyze_tool_usage(
          [%{actor_id: String.t(), tools: [String.t()]}],
          [map()]
        ) :: [%{actor_id: String.t(), tool_name: String.t()}]
  def analyze_tool_usage(actor_tool_visibility, usage_events) do
    usage_by_actor =
      Enum.group_by(usage_events, fn e -> payload_get(e, "actor_id") end)

    used_pairs =
      usage_events
      |> Enum.map(fn e -> {payload_get(e, "actor_id"), payload_get(e, "tool_name")} end)
      |> MapSet.new()

    for %{actor_id: actor_id, tools: tools} <- actor_tool_visibility,
        Map.has_key?(usage_by_actor, actor_id),
        tool_name <- tools,
        not MapSet.member?(used_pairs, {actor_id, tool_name}),
        do: %{actor_id: actor_id, tool_name: tool_name}
  end

  defp safe_describe_for_actor(actor_id) do
    Crane.ExpertiseDirectoryServer.describe_for_actor(actor_id)
    |> Enum.map(&Map.get(&1, :name))
    |> Enum.reject(&is_nil/1)
  rescue
    e ->
      Crane.FailSoft.record("system_sweep.safe_describe_for_actor", e)
      []
  end

  @spec detect_and_emit_systemic_failures(DateTime.t() | nil) :: [map()]
  def detect_and_emit_systemic_failures(since) do
    failure_events = events_since(since, @tool_failure_stream)
    patterns = detect_systemic_patterns(failure_events)

    for pattern <- patterns do
      EventLog.append(@systemic_stream, "systemic_failure_detected", %{
        tool_name: pattern.tool_name,
        failure_class: pattern.failure_class,
        affected_actors: pattern.affected_actors,
        description: pattern.description
      })

      Crane.Trace.open("systemic_failure", %{
        key: "#{pattern.tool_name}:#{pattern.failure_class}",
        text: pattern.description,
        written_by: "system_sweep",
        source: %{
          stream: @systemic_stream,
          type: "systemic_failure_detected",
          affected_actors: pattern.affected_actors
        }
      })
    end

    patterns
  end

  @spec detect_systemic_patterns([map()]) :: [map()]
  def detect_systemic_patterns(failure_events) do
    failure_events
    |> Enum.group_by(fn e ->
      {payload_get(e, "tool_name"), payload_get(e, "failure_class")}
    end)
    |> Enum.map(fn {{tool_name, failure_class}, events} ->
      actors =
        events
        |> Enum.map(&payload_get(&1, "actor_id"))
        |> Enum.reject(&is_nil/1)
        |> Enum.uniq()

      %{tool_name: tool_name, failure_class: failure_class, affected_actors: actors}
    end)
    |> Enum.filter(fn %{affected_actors: actors} ->
      length(actors) >= @systemic_actor_threshold
    end)
    |> Enum.map(fn %{tool_name: tool_name, failure_class: failure_class, affected_actors: actors} =
                     pattern ->
      Map.put(
        pattern,
        :description,
        "Tool '#{tool_name}' failing with #{failure_class} across #{length(actors)} actors"
      )
    end)
  end

  @doc false
  def build_proposals(
        gap_analysis,
        systemic_events,
        credibility_alerts,
        version_instability,
        unused_tools \\ []
      ) do
    unresolved_proposals =
      for %{actor_id: actor_id, gap_count: count} <- gap_analysis.unresolved_gaps,
          count > 3,
          do: %{
            type: :governance_proposal,
            decision_type: :escalate_human,
            subject: "#{actor_id} has #{count} unresolved gaps"
          }

    systemic_proposals =
      for pattern <- gap_analysis.systemic_patterns,
          do: %{
            type: :governance_proposal,
            decision_type: :escalate_human,
            subject:
              "Cross-actor #{pattern.pattern} pattern affecting #{length(pattern.affected_actors)} actors"
          }

    systemic_event_proposals =
      for event <- systemic_events,
          do: %{
            type: :research_session_proposal,
            decision_type: :escalate_human,
            subject: "Systemic issue: #{payload_get(event, "description", event.type)}"
          }

    credibility_proposals = Enum.map(credibility_alerts, &build_credibility_proposal/1)

    unused_tool_proposals =
      for %{actor_id: actor_id, tool_name: tool_name} <- unused_tools,
          do: %{
            type: :governance_proposal,
            decision_type: :escalate_human,
            subject: %{
              actor_id: actor_id,
              tool_name: tool_name,
              reason:
                "tool '#{tool_name}' visible to #{actor_id} but never invoked in tracked usage window"
            }
          }

    instability_proposals =
      for %{actor_id: actor_id} <- version_instability,
          do: %{
            type: :governance_proposal,
            decision_type: :escalate_human,
            subject: "#{actor_id} shows promote→demote instability pattern"
          }

    unresolved_proposals ++
      systemic_proposals ++
      systemic_event_proposals ++
      credibility_proposals ++
      unused_tool_proposals ++
      instability_proposals
  end

  defp build_credibility_proposal(%{
         actor_id: actor_id,
         domain: domain,
         score: score,
         has_gap_events: true
       }) do
    %{
      type: :governance_proposal,
      decision_type: :actor_demote,
      subject: %{
        actor_id: actor_id,
        reason: "credibility #{score} in #{domain} with active gap events"
      }
    }
  end

  defp build_credibility_proposal(%{
         actor_id: actor_id,
         domain: domain,
         score: score,
         has_gap_events: false
       }) do
    %{
      type: :governance_proposal,
      decision_type: :escalate_human,
      subject: %{
        actor_id: actor_id,
        reason:
          "credibility #{score} in #{domain} declined with no corresponding gap event " <>
            "— investigate before deciding demote"
      }
    }
  end

  @doc false
  def submit_governance_proposals(
        proposals,
        sweep_id,
        sync_fn \\ &AddressBoardBridge.sync_escalations/1
      ) do
    {eligible, held} = Enum.split_with(proposals, &board_escalation?/1)

    {created, error} =
      try do
        {sync_fn.(eligible), nil}
      rescue
        e -> {[], Exception.message(e)}
      catch
        kind, reason -> {[], "#{kind}: #{inspect(reason, limit: 8)}"}
      end

    if error,
      do: Logger.warning("[system_sweep] #{sweep_id}: board escalation sync failed: #{error}")

    summary = %{
      sweep_id: sweep_id,
      eligible: length(eligible),
      created: Enum.map(created, &(&1["source_id"] || &1["id"])),
      held: Enum.frequencies_by(held, &held_kind/1),
      error: error
    }

    EventLog.append(@stream, "sweep_escalations_synced", summary)
    summary
  end

  defp board_escalation?(%{decision_type: :escalate_human, subject: %{actor_id: a, tool_name: t}})
       when is_binary(a) and is_binary(t),
       do: true

  defp board_escalation?(_), do: false

  defp held_kind(%{decision_type: type, subject: subject}) when is_binary(subject) do
    cond do
      subject =~ ~r/ has \d+ unresolved gaps$/ -> "unresolved_gaps"
      String.starts_with?(subject, "Cross-actor ") -> "cross_actor_pattern"
      String.starts_with?(subject, "Systemic issue: ") -> "systemic_event"
      true -> "#{type}:text"
    end
  end

  defp held_kind(%{subject: %{reason: "credibility " <> _}}), do: "credibility"
  defp held_kind(%{decision_type: type}), do: "#{type}"
  defp held_kind(_), do: "unknown"

  defp payload_get(%{payload: payload}, key, default \\ nil)
       when is_map(payload) do
    Map.get(payload, key, Map.get(payload, to_string(key), default))
  end

  defp payload_get(_, _, default), do: default
end
