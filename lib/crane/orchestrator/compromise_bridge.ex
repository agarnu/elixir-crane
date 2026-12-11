# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.CompromiseBridge do
  @moduledoc """
  Scans the governance council event stream for topics whose winning stance has held a
  supermajority, with enough participants, both now and at the start of a stability window.
  Each such compromise is registered on the address board as a parent item with three
  subtasks: drafting a Pipeline subject, recommending an electorate and threshold, and an
  arbiter review step. The module never opens a Pipeline or records a decision itself.
  Registrations are throttled by a cooldown per topic and scope, and skipped when a pending
  item already carries the same source id. Failures are logged and returned in the result
  rather than raised.
  - tick/0 runs one scan and registration pass
  - candidates/2 returns stable candidates without writing
  - stable_candidates/5 applies the stability checks
  - registration_items/2 builds the parent and subtask payloads
  - Config keys: council_bridge_supermajority, council_bridge_stability_days,
    council_bridge_min_participants, council_bridge_cooldown_days, council_bridge_arbiter
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog
  alias Crane.Governance.Council

  @stream "orchestrator:compromise_bridge"
  @council_stream "governance:council"
  @replay_limit 2_000
  @cooldown_scan_limit 500

  @default_supermajority 2 / 3
  @default_stability_days 14
  @default_min_participants 3
  @default_cooldown_days 30

  @spec tick() :: %{
          required(:registered | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick do
    now = DateTime.utc_now()
    {topics, candidates} = scan(now, &EventLog.recent/2)
    pending = pending_source_ids(AddressBoard.all_pending())
    cooled = recently_registered(now)

    registered =
      candidates
      |> Enum.reject(fn cand ->
        sid = source_id(cand.topic, cand.scope)
        MapSet.member?(pending, sid) or MapSet.member?(cooled, {cand.topic, cand.scope})
      end)
      |> Enum.count(&register/1)

    %{examined: topics, registered: registered}
  rescue
    e ->
      Logger.warning("[compromise_bridge] tick failed: #{Exception.message(e)}")
      %{registered: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[compromise_bridge] tick failed: #{inspect(reason)}")
      %{registered: 0, examined: 0, error: "exit: #{inspect(reason)}"}
  end

  @doc false
  @spec candidates(DateTime.t(), (String.t(), pos_integer() -> [map()])) :: [map()]
  def candidates(now, reader \\ &EventLog.recent/2) do
    {_topics, candidates} = scan(now, reader)
    candidates
  end

  defp scan(now, reader) do
    events = council_events(reader)
    current = Council.from_events(events)
    cutoff = DateTime.add(now, -round(stability_days() * 86_400), :second)
    past = Council.from_events(events_until(events, cutoff))

    candidates =
      stable_candidates(current, past, now, cutoff,
        supermajority: supermajority(),
        min_participants: min_participants()
      )

    {length(Council.topics(current)), candidates}
  end

  @spec stable_candidates(Council.t(), Council.t(), DateTime.t(), DateTime.t(), keyword()) ::
          [map()]
  def stable_candidates(current, past, now, cutoff, opts) do
    supermajority = Keyword.fetch!(opts, :supermajority)
    min_participants = Keyword.fetch!(opts, :min_participants)

    for topic <- Council.topics(current),
        is_nil(topic.merged_into),
        scope <- Council.scopes(current, topic.id),
        {:ok, t_now} <- [Council.tally(current, topic.id, scope, now: now)],
        {:ok, t_past} <- [tally_past(past, topic.id, scope, cutoff)],
        same_rev?(current, past, topic.id),
        stance_now = winning(t_now, supermajority, min_participants),
        stance_past = winning(t_past, supermajority, min_participants),
        stance_now != nil,
        stance_now == stance_past do
      %{
        topic: topic.id,
        question: topic.question,
        stances: topic.stances,
        scope: scope,
        stance: stance_now,
        tally_now: t_now,
        tally_past: t_past,
        window_start: DateTime.to_iso8601(cutoff),
        window_end: DateTime.to_iso8601(now)
      }
    end
  end

  defp tally_past(past, topic_id, scope, cutoff) do
    case Council.tally(past, topic_id, scope, now: cutoff) do
      {:ok, t} -> {:ok, t}
      {:error, _} -> :skip
    end
  end

  defp same_rev?(current, past, topic_id) do
    with %{question_rev: rev_now} <- topic_of(current, topic_id),
         %{question_rev: rev_past} <- topic_of(past, topic_id) do
      rev_now == rev_past
    else
      _ -> false
    end
  end

  defp topic_of(council, topic_id),
    do: Enum.find(Council.topics(council), &(&1.id == topic_id))

  @spec winning(map(), number(), pos_integer()) :: String.t() | nil
  def winning(tally, supermajority, min_participants) do
    total = tally.counts |> Map.values() |> Enum.sum()

    with true <- tally.participants >= min_participants,
         true <- total > 0,
         {stance, weight} <- Enum.max_by(tally.counts, fn {_s, w} -> w end, fn -> nil end),
         true <- weight / total >= supermajority do
      stance
    else
      _ -> nil
    end
  end

  @spec source_id(String.t(), String.t()) :: String.t()
  def source_id(topic, scope), do: "compromise-bridge:#{topic}:#{scope}"

  @spec registration_items(map(), String.t()) :: [map()]
  def registration_items(cand, arbiter) do
    sid = source_id(cand.topic, cand.scope)
    pct = Float.round(share(cand.tally_now) * 100.0, 1)

    parent = %{
      "title" =>
        "Stable compromise on '#{cand.topic}' (#{cand.scope}): #{cand.stance} — " <>
          "propose a Pipeline?",
      "role" => "actor",
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => sid,
      "context" => %{
        "topic" => cand.topic,
        "question" => cand.question,
        "stances" => cand.stances,
        "scope" => cand.scope,
        "stance" => cand.stance,
        "window" => %{"from" => cand.window_start, "to" => cand.window_end},
        "tally_now" => tally_payload(cand.tally_now),
        "tally_at_window_start" => tally_payload(cand.tally_past),
        "note" =>
          "This tally is PERCEPTION, not a verdict. The council stance " <>
            "'#{cand.stance}' has held >=#{pct}% of decayed weight across the " <>
            "whole window. This registration proposes turning it into a Pipeline " <>
            "proposal whose passage would apply the compromise — the Pipeline is " <>
            "the only decision instrument; nothing is decided until it passes."
      },
      "next_step" =>
        "Subtasks below (same source_id prefix): draft the Pipeline subject " <>
          "(s1), recommend electorate + threshold (s2); the arbiter reviews and " <>
          "opens or declines the Pipeline (s3). Claim s1/s2 with claim_task, or " <>
          "a tutor/arbiter may assign them by setting an addressee.",
      "tags" => ["crane", "governance", "council", "orchestrator", "compromise-bridge"]
    }

    ctx = fn extra ->
      Map.merge(
        %{"topic" => cand.topic, "scope" => cand.scope, "stance" => cand.stance, "parent" => sid},
        extra
      )
    end

    s1 = %{
      "title" => "Compromise '#{cand.topic}' (#{cand.scope}) — s1: draft Pipeline subject",
      "role" => "actor",
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => "#{sid}:s1",
      "context" =>
        ctx.(%{
          "task" =>
            "Draft the subject text for a Pipeline proposal that would apply the " <>
              "compromise stance '#{cand.stance}' on '#{cand.question}'. State what " <>
              "would concretely change, for whom, and how it could be reversed. " <>
              "Full tally context is on the parent item (#{sid})."
        }),
      "next_step" =>
        "claim_task this item, then attach your draft via share_opinion on topic:#{cand.topic}",
      "tags" => ["crane", "governance", "compromise-bridge", "subtask"]
    }

    s2 = %{
      "title" =>
        "Compromise '#{cand.topic}' (#{cand.scope}) — s2: recommend electorate + threshold",
      "role" => "actor",
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => "#{sid}:s2",
      "context" =>
        ctx.(%{
          "task" =>
            "Recommend who should vote on this compromise (a roster — e.g. the " <>
              "#{cand.scope} members, or the tally's participants) and what " <>
              "threshold its Pipeline should carry. The tally's participants are " <>
              "listed on the parent item (#{sid})."
        }),
      "next_step" =>
        "claim_task this item, then attach your recommendation via share_opinion on topic:#{cand.topic}",
      "tags" => ["crane", "governance", "compromise-bridge", "subtask"]
    }

    s3 = %{
      "title" =>
        "Compromise '#{cand.topic}' (#{cand.scope}) — s3: review and open (or decline) the Pipeline",
      "role" => "arbiter",
      "addressee" => arbiter,
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => "#{sid}:s3",
      "context" =>
        ctx.(%{
          "task" =>
            "Review s1's subject draft and s2's electorate/threshold " <>
              "recommendation, then open the Pipeline (PipelineServer.propose with " <>
              "a roster scope) or decline with a note on the parent item. This is " <>
              "the ONLY step that turns the stable tally into a decision proposal " <>
              "— the bridge itself never opens one. Internal step: not for the " <>
              "user's inbox (escalation boundary)."
        }),
      "next_step" =>
        "After s1/s2 resolve: open the Pipeline or decline; mark parent done either way",
      "tags" => ["crane", "governance", "compromise-bridge", "arbiter"]
    }

    [parent, s1, s2, s3]
  end

  defp share(tally) do
    total = tally.counts |> Map.values() |> Enum.sum()
    if total > 0, do: Map.get(tally.counts, mode_of(tally), 0) / total, else: 0.0
  end

  defp mode_of(tally), do: tally.mode

  defp tally_payload(t) do
    %{
      "counts" => t.counts,
      "raw_counts" => t.raw_counts,
      "mode" => t.mode,
      "participants" => t.participants,
      "stale" => t.stale,
      "as_of" => t.as_of
    }
  end

  defp register(cand) do
    emit("compromise_registered", %{
      "topic" => cand.topic,
      "scope" => cand.scope,
      "stance" => cand.stance,
      "source_id" => source_id(cand.topic, cand.scope),
      "share_now" => Float.round(share(cand.tally_now), 4),
      "share_at_window_start" => Float.round(share(cand.tally_past), 4),
      "participants_now" => cand.tally_now.participants,
      "participants_at_window_start" => cand.tally_past.participants,
      "window" => %{"from" => cand.window_start, "to" => cand.window_end}
    })

    cand
    |> registration_items(arbiter())
    |> Enum.map(fn attrs ->
      case AddressBoard.create(attrs) do
        {:ok, _} ->
          true

        {:error, reason} ->
          Logger.warning(
            "[compromise_bridge] AddressBoard.create failed for #{attrs["source_id"]}: #{inspect(reason)}"
          )

          false
      end
    end)
    |> Enum.any?()
  end

  defp council_events(reader) do
    reader.(@council_stream, @replay_limit)
    |> Enum.reverse()
    |> Enum.map(fn e -> {Map.get(e, :type), Map.get(e, :payload) || %{}, Map.get(e, :at)} end)
  end

  @doc false
  @spec events_until([{term(), map(), term()}], DateTime.t()) :: [{term(), map(), term()}]
  def events_until(events, cutoff) do
    Enum.filter(events, fn {_type, _payload, at} ->
      case to_datetime(at) do
        {:ok, dt} -> DateTime.compare(dt, cutoff) != :gt
        :error -> true
      end
    end)
  end

  @doc false
  @spec recently_registered(DateTime.t(), (String.t(), pos_integer() -> [map()])) :: MapSet.t()
  def recently_registered(now, reader \\ &EventLog.recent/2) do
    cooldown_s = round(cooldown_days() * 86_400)

    reader.(@stream, @cooldown_scan_limit)
    |> Enum.filter(fn e ->
      Map.get(e, :type) == "compromise_registered" and
        case to_datetime(Map.get(e, :at)) do
          {:ok, dt} -> DateTime.diff(now, dt, :second) < cooldown_s
          :error -> false
        end
    end)
    |> Enum.map(fn e ->
      p = Map.get(e, :payload) || %{}
      {p["topic"], p["scope"]}
    end)
    |> MapSet.new()
  rescue
    e ->
      Crane.FailSoft.record("compromise_bridge.recently_registered", e)
      MapSet.new()
  catch
    :exit, reason ->
      Crane.FailSoft.record("compromise_bridge.recently_registered", {:exit, reason})
      MapSet.new()
  end

  defp to_datetime(%DateTime{} = dt), do: {:ok, dt}
  defp to_datetime(%NaiveDateTime{} = ndt), do: {:ok, DateTime.from_naive!(ndt, "Etc/UTC")}

  defp to_datetime(iso) when is_binary(iso) do
    case DateTime.from_iso8601(iso) do
      {:ok, dt, _} -> {:ok, dt}
      _ -> :error
    end
  end

  defp to_datetime(_), do: :error

  defp pending_source_ids(pending_items) do
    pending_items
    |> Enum.map(&Map.get(&1, "source_id"))
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp emit(type, payload) do
    EventLog.append(@stream, type, payload)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  @spec supermajority() :: number()
  def supermajority do
    Application.get_env(:crane, :council_bridge_supermajority, @default_supermajority)
  end

  @spec stability_days() :: number()
  def stability_days do
    Application.get_env(:crane, :council_bridge_stability_days, @default_stability_days)
  end

  @spec min_participants() :: pos_integer()
  def min_participants do
    Application.get_env(:crane, :council_bridge_min_participants, @default_min_participants)
  end

  @spec cooldown_days() :: number()
  def cooldown_days do
    Application.get_env(:crane, :council_bridge_cooldown_days, @default_cooldown_days)
  end

  @spec arbiter() :: String.t()
  def arbiter do
    Application.get_env(:crane, :council_bridge_arbiter, Crane.Principals.responsible())
  end
end
