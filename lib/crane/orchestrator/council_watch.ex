# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Orchestrator.CouncilWatch do
  @moduledoc """
  Periodically inspects the governance council and raises advisory items on the AddressBoard
  for the orchestrator to act on. It checks three conditions: an actor holding close to the
  active position cap, topics with no casts for a configured number of days, and pairs of open
  topics whose questions overlap heavily. Each item carries a source_id, and items whose
  source_id is already pending are not created again. Each created item is recorded to the
  orchestrator:council_watch event stream, and failures are logged and reported rather than
  raised.
  - tick/0 runs one pass and returns counts per category, the number of topics examined, and
    an error message if the pass failed.
  - cap_warning_items/4, stale_topic_items/5 and duplicate_topic_items/3 build item attribute
    maps without writing them.
  - Thresholds come from the :crane application env keys council_cap_warn_threshold,
    council_stale_topic_days and council_duplicate_threshold.
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog
  alias Crane.Governance.{Council, CouncilServer}

  @stream "orchestrator:council_watch"

  @default_warn_threshold 20
  @default_stale_days 60
  @default_duplicate_threshold 0.5

  @spec tick() :: %{
          required(:cap_warnings | :stale_topics | :duplicates | :examined) => non_neg_integer(),
          optional(:error) => String.t()
        }
  def tick do
    pending = AddressBoard.all_pending()
    topics = CouncilServer.topics()

    cap_items =
      cap_warning_items(
        CouncilServer.actor_loads(),
        pending,
        warn_threshold(),
        Council.active_position_cap()
      )

    stale_items =
      stale_topic_items(
        topics,
        CouncilServer.topic_activity(),
        pending,
        stale_days(),
        DateTime.utc_now()
      )

    dup_items = duplicate_topic_items(topics, pending, duplicate_threshold())

    %{
      examined: length(topics),
      cap_warnings: dispatch(cap_items, "cap_warning_raised"),
      stale_topics: dispatch(stale_items, "stale_topic_flagged"),
      duplicates: dispatch(dup_items, "duplicate_topics_flagged")
    }
  rescue
    e ->
      Logger.warning("[council_watch] tick failed: #{Exception.message(e)}")
      %{cap_warnings: 0, stale_topics: 0, duplicates: 0, examined: 0, error: Exception.message(e)}
  catch
    :exit, reason ->
      Logger.warning("[council_watch] tick failed: #{inspect(reason)}")

      %{
        cap_warnings: 0,
        stale_topics: 0,
        duplicates: 0,
        examined: 0,
        error: "exit: #{inspect(reason)}"
      }
  end

  @spec cap_warning_source_id(term()) :: String.t()
  def cap_warning_source_id(actor), do: "council-cap-warning:#{actor}"

  @spec cap_warning_items(%{term() => non_neg_integer()}, [map()], number(), pos_integer()) :: [
          map()
        ]
  def cap_warning_items(actor_loads, pending_items, threshold, cap) do
    pending = pending_source_ids(pending_items)

    actor_loads
    |> Enum.filter(fn {_actor, n} -> n >= threshold end)
    |> Enum.map(fn {actor, n} ->
      %{
        "title" => "Council position load: #{actor} holds #{n} of #{cap} active positions",
        "role" => "actor",
        "addressee" => to_string(actor),
        "channel" => "governance",
        "status" => "pending",
        "priority" => "normal",
        "source_id" => cap_warning_source_id(actor),
        "context" =>
          "You currently hold #{n} distinct standing positions on the governance " <>
            "council (cap: #{cap}). At the cap, each new position mechanically prunes " <>
            "your least-recently-affirmed one (with a position_pruned audit event) — " <>
            "you would no longer be choosing which positions you keep.",
        "next_step" =>
          "Review your standing positions (governance_board) and withdraw the ones " <>
            "you no longer hold: cast_position with topic (+scope) and retract=true. " <>
            "Re-cast the ones you still mean, to refresh their conviction.",
        "tags" => ["crane", "governance", "council", "orchestrator", "cap-warning"]
      }
    end)
    |> Enum.reject(&MapSet.member?(pending, &1["source_id"]))
  end

  @spec stale_topic_source_id(String.t()) :: String.t()
  def stale_topic_source_id(topic_id), do: "council-stale-topic:#{topic_id}"

  @spec stale_topic_items(
          [map()],
          %{String.t() => String.t() | nil},
          [map()],
          number(),
          DateTime.t()
        ) :: [map()]
  def stale_topic_items(topics, activity, pending_items, stale_days, now) do
    pending = pending_source_ids(pending_items)

    topics
    |> Enum.filter(fn t ->
      is_nil(t.merged_into) and t.meta["seeded"] != true and
        stale?(Map.get(activity, t.id), stale_days, now)
    end)
    |> Enum.map(fn t ->
      %{
        "title" => "Stale council topic: #{t.id} (no cast in #{stale_days}+ days)",
        "role" => "arbiter",
        "addressee" => Crane.Orchestrator.CompromiseBridge.arbiter(),
        "channel" => "governance",
        "status" => "pending",
        "priority" => "normal",
        "source_id" => stale_topic_source_id(t.id),
        "context" =>
          "Council topic '#{t.id}' (\"#{String.slice(t.question, 0, 160)}\") has had no " <>
            "cast for over #{stale_days} days — with the default conviction half-life, " <>
            "every standing position has decayed below 25% tally weight. The topic is " <>
            "perception-noise: it looks open but nobody is affirming anything on it.",
        "next_step" =>
          "Retire it by merging into a live successor topic " <>
            "(CouncilServer.merge_topics(source, target, stance_map: %{...}, " <>
            "merged_by: \"...\")), re-declare it with a sharper question, or leave it " <>
            "deliberately — decay already mutes it in tallies.",
        "tags" => ["crane", "governance", "council", "orchestrator", "stale-topic"]
      }
    end)
    |> Enum.reject(&MapSet.member?(pending, &1["source_id"]))
  end

  defp stale?(nil, _days, _now), do: false

  defp stale?(last_at, stale_days, now) when is_binary(last_at) do
    case DateTime.from_iso8601(last_at) do
      {:ok, at, _} -> DateTime.diff(now, at, :second) >= stale_days * 86_400
      _ -> false
    end
  end

  @spec duplicate_source_id(String.t(), String.t()) :: String.t()
  def duplicate_source_id(a, b) do
    [x, y] = Enum.sort([a, b])
    "council-merge-proposal:#{x}+#{y}"
  end

  @spec duplicate_topic_items([map()], [map()], number()) :: [map()]
  def duplicate_topic_items(topics, pending_items, threshold) do
    pending = pending_source_ids(pending_items)
    live = Enum.filter(topics, &is_nil(&1.merged_into))

    for {a, i} <- Enum.with_index(live),
        b <- Enum.drop(live, i + 1),
        a.scope_kind == b.scope_kind,
        score = Council.question_similarity(a.question, b.question),
        score >= threshold,
        item = duplicate_attrs(a, b, score),
        not MapSet.member?(pending, item["source_id"]) do
      item
    end
  end

  defp duplicate_attrs(a, b, score) do
    %{
      "title" => "Possible duplicate council topics: #{a.id} ~ #{b.id}",
      "role" => "arbiter",
      "addressee" => Crane.Orchestrator.CompromiseBridge.arbiter(),
      "channel" => "governance",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => duplicate_source_id(a.id, b.id),
      "context" =>
        "Two open council topics ask #{Float.round(score * 100.0, 0)}%-similar questions " <>
          "and split one electorate's voice across two tallies (polyvalence):\n" <>
          "  #{a.id}: \"#{String.slice(a.question, 0, 140)}\"\n" <>
          "  #{b.id}: \"#{String.slice(b.question, 0, 140)}\"\n" <>
          "This is a mechanical token-overlap signal, not a semantic judgment — " <>
          "verify before acting.",
      "next_step" =>
        "If they are the same question, merge the newer/narrower into the older/" <>
          "broader: CouncilServer.merge_topics(source, target, stance_map: " <>
          "%{\"src_stance\" => \"tgt_stance\", ...}, merged_by: \"...\"). Positions " <>
          "move (never copy), and the source becomes a pointer. If they are " <>
          "genuinely distinct, resolve this item — it will not re-fire while pending.",
      "tags" => ["crane", "governance", "council", "orchestrator", "duplicate-topics"]
    }
  end

  defp dispatch(items, audit_type) do
    Enum.count(items, fn attrs ->
      case AddressBoard.create(attrs) do
        {:ok, _item} ->
          emit(audit_type, %{
            "source_id" => attrs["source_id"],
            "title" => attrs["title"],
            "role" => attrs["role"],
            "addressee" => attrs["addressee"]
          })

          true

        {:error, reason} ->
          Logger.warning(
            "[council_watch] AddressBoard.create failed for #{attrs["source_id"]}: #{inspect(reason)}"
          )

          false
      end
    end)
  end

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

  @spec warn_threshold() :: number()
  def warn_threshold do
    Application.get_env(:crane, :council_cap_warn_threshold, @default_warn_threshold)
  end

  @spec stale_days() :: number()
  def stale_days do
    Application.get_env(:crane, :council_stale_topic_days, @default_stale_days)
  end

  @spec duplicate_threshold() :: number()
  def duplicate_threshold do
    Application.get_env(:crane, :council_duplicate_threshold, @default_duplicate_threshold)
  end
end
