# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.RetroPgf do
  @moduledoc """
  Runs periodic retrospective evaluation rounds over actor credibility for the improvement
  loop. The process polls on a timer and starts a round once enough sweep_completed events
  have accumulated since the last completed round. Each round gathers gap, tool usage, tool
  failure, governance decision, and reputation events per actor, then computes each actor's
  credibility change against the stored baseline. Actors with enough evidence and a large
  enough rise are marked high-impact, and the round is written as a round_completed event with
  the period, credibility snapshot, and a note that no proposals are produced. The last round
  is replayed on startup to restore the baseline.
  - check_round/0 forces a round check and returns :ok
  - last_round_at/0 returns the time of the last completed round
  - :improvement_retropgf_rounds_per_group sets how many sweeps trigger a round
  - :improvement_retropgf_min_evidence_events sets the minimum evidence count for high-impact
  - :improvement_retropgf_credibility_delta_threshold sets the minimum credibility rise for
    high-impact
  """

  use GenServer
  require Logger

  alias Crane.EventLog
  alias Crane.ExpertiseDirectoryServer

  @stream "improvement:retropgf"
  @sweep_stream "improvement:sweep"
  @gaps_stream "improvement:gaps"
  @tool_usage_stream "improvement:tool_usage"
  @tool_failure_stream "improvement:tool_failures"
  @governance_stream "governance:ledger"
  @reputation_stream "reputation"
  @rounds_per_epoch_group 10
  @min_evidence_events 5
  @credibility_delta_threshold 0.05
  @cred_prior 0.5
  @stream_read_limit 1000
  @poll_interval_ms :timer.hours(1)
  @relevant_decision_types [
    "actor_promote",
    ":actor_promote",
    "actor_demote",
    ":actor_demote",
    "resource_realloc",
    ":resource_realloc",
    "escalate_human",
    ":escalate_human"
  ]

  @reputation_event_types [
    "credibility_reinforce",
    "credibility_degrade",
    "credibility_neutral"
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  def check_round, do: GenServer.call(__MODULE__, :check_round, :timer.seconds(30))

  def last_round_at, do: GenServer.call(__MODULE__, :last_round_at)

  @impl true
  def init(opts) do
    state = %{
      last_round_at: nil,
      last_credibility_snapshot: %{},
      poll_interval_ms: Keyword.get(opts, :poll_interval_ms, @poll_interval_ms),
      rounds_per_epoch_group:
        Keyword.get(
          opts,
          :rounds_per_epoch_group,
          Application.get_env(
            :crane,
            :improvement_retropgf_rounds_per_group,
            @rounds_per_epoch_group
          )
        ),
      min_evidence_events:
        Keyword.get(
          opts,
          :min_evidence_events,
          Application.get_env(
            :crane,
            :improvement_retropgf_min_evidence_events,
            @min_evidence_events
          )
        ),
      credibility_delta_threshold:
        Keyword.get(
          opts,
          :credibility_delta_threshold,
          Application.get_env(
            :crane,
            :improvement_retropgf_credibility_delta_threshold,
            @credibility_delta_threshold
          )
        )
    }

    state = replay_last_round(state)
    schedule_check(state)

    Logger.info("[retro_pgf] started, last round: #{inspect(state.last_round_at)}")

    {:ok, state}
  end

  @impl true
  def handle_info(:check_round, state) do
    state = maybe_run_round(state)
    schedule_check(state)
    {:noreply, state}
  end

  @impl true
  def handle_call(:check_round, _from, state) do
    state = maybe_run_round(state)
    {:reply, :ok, state}
  end

  def handle_call(:last_round_at, _from, state) do
    {:reply, state.last_round_at, state}
  end

  defp replay_last_round(state) do
    case EventLog.recent(@stream, 1) do
      [%{at: at} = e | _] ->
        %{state | last_round_at: at, last_credibility_snapshot: stored_snapshot(e)}

      _ ->
        state
    end
  end

  @spec stored_snapshot(map()) :: %{String.t() => %{String.t() => float()}}
  def stored_snapshot(%{payload: payload}) when is_map(payload) do
    case payload["credibility_snapshot"] || payload[:credibility_snapshot] do
      %{} = snap ->
        for {actor, domains} <- snap, is_map(domains), into: %{} do
          {to_string(actor),
           for({d, v} <- domains, is_number(v), into: %{}, do: {to_string(d), v * 1.0})}
        end

      _ ->
        %{}
    end
  end

  def stored_snapshot(_), do: %{}

  defp schedule_check(state) do
    Process.send_after(self(), :check_round, state.poll_interval_ms)
  end

  defp maybe_run_round(state) do
    sweep_events = safe_sweep_events()

    if round_due?(sweep_events, state.last_round_at, state.rounds_per_epoch_group) do
      run_round(state)
    else
      state
    end
  end

  @spec round_due?(list(map()), DateTime.t() | nil, pos_integer()) :: boolean()
  def round_due?(sweep_events, since, threshold \\ @rounds_per_epoch_group) do
    length(filter_since(sweep_events, since)) >= threshold
  end

  @spec filter_since(list(map()), DateTime.t() | nil) :: list(map())
  def filter_since(events, nil), do: events

  def filter_since(events, since) do
    Enum.filter(events, fn e -> DateTime.compare(e.at, since) == :gt end)
  end

  defp safe_sweep_events do
    EventLog.recent(@sweep_stream, @stream_read_limit)
    |> Enum.filter(fn e -> e.type == "sweep_completed" end)
  rescue
    e ->
      Crane.FailSoft.record("retro_pgf.safe_sweep_events", e)
      []
  end

  defp run_round(state) do
    now = DateTime.utc_now()
    actors = safe_list_actors()
    evidence = gather_round_evidence(state.last_round_at)

    per_actor =
      for %{id: id} <- actors do
        actor_evidence = evidence_for_actor(id, evidence)
        cred_before = Map.get(state.last_credibility_snapshot, id, %{})
        cred_now = safe_get_all_credibility(id)
        delta = credibility_delta(cred_before, cred_now)

        %{
          actor_id: id,
          evidence_count: length(actor_evidence),
          credibility_delta: delta
        }
      end

    high_impact =
      Enum.filter(
        per_actor,
        &high_impact?(&1, state.min_evidence_events, state.credibility_delta_threshold)
      )

    round_id = "retropgf-#{Date.to_iso8601(DateTime.to_date(now))}"
    snapshot = snapshot_all(actors)

    EventLog.append(@stream, "round_completed", %{
      round_id: round_id,
      period: %{from: state.last_round_at, to: now},
      actors_evaluated: length(per_actor),
      high_impact_actors: high_impact,
      baseline: if(state.last_credibility_snapshot == %{}, do: "prior", else: "last_round"),
      credibility_snapshot: snapshot,
      proposals: "none: no resource-priority lever reads them"
    })

    Logger.info(
      "[retro_pgf] #{round_id}: #{length(per_actor)} actors evaluated, " <>
        "#{length(high_impact)} high-impact"
    )

    %{
      state
      | last_round_at: now,
        last_credibility_snapshot: snapshot
    }
  end

  defp snapshot_all(actors) do
    for %{id: id} <- actors, into: %{} do
      {id, safe_get_all_credibility(id)}
    end
  end

  defp gather_round_evidence(since) do
    %{
      gaps: filter_since(EventLog.recent(@gaps_stream, @stream_read_limit), since),
      tool_usage: filter_since(EventLog.recent(@tool_usage_stream, @stream_read_limit), since),
      tool_failures:
        filter_since(EventLog.recent(@tool_failure_stream, @stream_read_limit), since),
      governance: filter_since(EventLog.recent(@governance_stream, @stream_read_limit), since),
      reputation: filter_since(EventLog.recent(@reputation_stream, @stream_read_limit), since)
    }
  end

  @spec evidence_for_actor(String.t(), %{
          gaps: list(map()),
          tool_usage: list(map()),
          tool_failures: list(map()),
          governance: list(map()),
          reputation: list(map())
        }) :: list(map())
  def evidence_for_actor(actor_id, evidence) do
    gaps = Enum.filter(evidence.gaps, &(payload_get(&1, "actor_id") == actor_id))
    usage = Enum.filter(evidence.tool_usage, &(payload_get(&1, "actor_id") == actor_id))
    failures = Enum.filter(evidence.tool_failures, &(payload_get(&1, "actor_id") == actor_id))

    governance =
      evidence.governance
      |> Enum.filter(&relevant_governance_event?/1)
      |> Enum.filter(&(actor_id_from_governance_event(&1) == actor_id))

    reputation =
      evidence.reputation
      |> Enum.filter(&relevant_reputation_event?/1)
      |> Enum.filter(&(payload_get(&1, "actor_id") == actor_id))

    gaps ++ usage ++ failures ++ governance ++ reputation
  end

  defp relevant_governance_event?(e) do
    e.type == "decision_enacted" and payload_get(e, "decision_type") in @relevant_decision_types
  end

  defp relevant_reputation_event?(e), do: e.type in @reputation_event_types

  defp actor_id_from_governance_event(e) do
    e |> payload_get("subject") |> extract_actor_id()
  end

  defp extract_actor_id(%{"actor_id" => id}), do: id
  defp extract_actor_id(id) when is_binary(id), do: id
  defp extract_actor_id(_), do: nil

  @spec credibility_delta(map(), map()) :: %{String.t() => float()}
  def credibility_delta(cred_before, cred_now) do
    for {domain, now_score} <- cred_now, into: %{} do
      before_score = Map.get(cred_before, domain, @cred_prior)
      {domain, Float.round(now_score - before_score, 4)}
    end
  end

  @spec high_impact?(map(), pos_integer(), float()) :: boolean()
  def high_impact?(%{evidence_count: count, credibility_delta: delta}, min_evidence, threshold) do
    count >= min_evidence and
      delta |> Map.values() |> Enum.any?(&(&1 >= threshold))
  end

  @spec build_proposal(map(), String.t()) :: %{decision_type: atom(), subject: map()}
  def build_proposal(%{actor_id: actor_id, credibility_delta: delta, evidence_count: n}, round_id) do
    %{
      decision_type: :resource_realloc,
      subject: %{
        actor_id: actor_id,
        reason:
          "RetroPGF #{round_id}: credibility rose #{inspect(delta)} " <>
            "over #{n} evidence events — proposing resource-priority increase",
        round_id: round_id
      }
    }
  end

  defp safe_list_actors do
    ExpertiseDirectoryServer.list_actors()
  rescue
    e ->
      Crane.FailSoft.record("retro_pgf.safe_list_actors", e)
      []
  end

  defp safe_get_all_credibility(actor_id) do
    ExpertiseDirectoryServer.get_all_credibility(actor_id)
  rescue
    e ->
      Crane.FailSoft.record("retro_pgf.safe_get_all_credibility", e)
      %{}
  end

  defp payload_get(%{payload: payload}, key, default \\ nil)
       when is_map(payload) do
    Map.get(payload, key, Map.get(payload, to_string(key), default))
  end

  defp payload_get(_, _, default), do: default
end
