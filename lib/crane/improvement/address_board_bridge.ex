# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Improvement.AddressBoardBridge do
  @moduledoc """
  Bridges self-improvement signals onto the address board, the queue of items awaiting a
  decision. It turns stuck curiosity-loop topics and governance escalation proposals into
  pending board items, using a stable source_id so that a problem already pending is not
  posted again. It also closes board items for stuck topics once the topic has been resolved
  or abandoned, recording the closure as a decision attributed to the stuck-closer. The sync
  functions log a warning and return an empty list on failure instead of raising.
  - stuck_topic_items_to_create/3 builds board items for open topic_stuck events.
  - stuck_topic_items_to_close/2 returns resolution tuples for board items whose topic has
    closed.
  - sync_stuck_topics/0 fetches topics, closes decided stuck items, and posts new ones.
  - escalation_items_to_create/2 and sync_escalations/1 turn escalate_human proposals into
    board items.
  - escalation_source_id/1 derives a hashed source_id from a proposal subject.
  """

  require Logger

  alias Crane.AddressBoard
  alias Crane.EventLog

  @curiosity_stream "improvement:curiosity"
  @curiosity_scan_limit 500
  @closed_topic_statuses ["resolved", "abandoned"]

  @spec stuck_topic_source_id(String.t()) :: String.t()
  def stuck_topic_source_id(topic_id), do: "curiosity-stuck:#{topic_id}"

  @spec build_stuck_topic_attrs(map()) :: map()
  def build_stuck_topic_attrs(%{"topic_id" => topic_id} = payload) do
    dispatch_count = payload["dispatch_count"]

    %{
      "title" => "Curiosity-loop topic stuck: #{topic_id}",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => stuck_topic_source_id(topic_id),
      "context" =>
        "Curiosity-loop topic #{topic_id} has #{dispatch_count} dispatches with no " <>
          "sub-claim resolution (topic_stuck event, improvement:curiosity stream).",
      "next_step" =>
        "Review stuck topic #{topic_id} (#{dispatch_count} dispatches, no resolution) -- " <>
          "decide whether to reframe, abandon, or manually unstick it.",
      "tags" => ["crane", "curiosity-loop", "self-improvement"]
    }
  end

  @spec stuck_topic_items_to_create([map()], [map()], %{String.t() => String.t()} | nil) :: [
          map()
        ]
  def stuck_topic_items_to_create(events, pending_items, topic_statuses \\ nil) do
    pending_source_ids = pending_source_ids(pending_items)

    events
    |> Enum.filter(&(&1.type == "topic_stuck"))
    |> Enum.reduce(%{}, fn event, acc ->
      Map.put_new(acc, event.payload["topic_id"], event.payload)
    end)
    |> Map.values()
    |> Enum.filter(&still_open?(&1["topic_id"], topic_statuses))
    |> Enum.map(&build_stuck_topic_attrs/1)
    |> Enum.reject(&MapSet.member?(pending_source_ids, &1["source_id"]))
  end

  defp still_open?(_topic_id, nil), do: true

  defp still_open?(topic_id, statuses),
    do: Map.get(statuses, topic_id) not in [nil | @closed_topic_statuses]

  @spec stuck_topic_items_to_close([map()], %{String.t() => map()}) :: [
          {String.t(), String.t(), String.t()}
        ]
  def stuck_topic_items_to_close(items, topics_by_id) do
    Enum.flat_map(items, fn item ->
      with "curiosity-stuck:" <> topic_id <- to_string(item["source_id"]),
           false <- AddressBoard.terminal_status?(item["status"]),
           %{"status" => status} = topic when status in @closed_topic_statuses <-
             Map.get(topics_by_id, topic_id) do
        [{item["id"], "resolved", stuck_resolution(topic_id, topic)}]
      else
        _ -> []
      end
    end)
  end

  defp stuck_resolution(topic_id, topic) do
    why =
      case {topic["status"], topic["reason"], topic["decided_by"]} do
        {"abandoned", reason, by} when is_binary(reason) ->
          "abandoned#{if is_binary(by), do: " by #{by}", else: ""}: #{reason}"

        {"abandoned", _, by} ->
          "abandoned#{if is_binary(by), do: " by #{by}", else: ""} (no reason recorded on the topic)"

        {"resolved", _, _} ->
          "resolved by its own investigation cycle (last outcome #{topic["last_completed_outcome"] || "unknown"})"
      end

    "Closed by the curiosity-stuck self-closer: topic #{topic_id} is #{why}. The stuck flag " <>
      "asked for a decision on the topic; the topic now carries one."
  end

  @spec sync_stuck_topics() :: [map()]
  def sync_stuck_topics do
    case Crane.Improvement.CuriosityLoop.fetch_topics() do
      {:ok, topics} ->
        by_id = Map.new(topics, &{&1["topic_id"], &1})
        close_decided_stuck_items(by_id)

        @curiosity_stream
        |> EventLog.recent(@curiosity_scan_limit)
        |> stuck_topic_items_to_create(
          AddressBoard.all_pending(),
          Map.new(by_id, fn {id, t} -> {id, t["status"]} end)
        )
        |> Enum.flat_map(&create_item/1)

      {:error, reason} ->
        Logger.warning(
          "[address_board_bridge] sync_stuck_topics: topic queue unreadable (#{inspect(reason)}); nothing posted or closed"
        )

        []
    end
  rescue
    e ->
      Logger.warning("[address_board_bridge] sync_stuck_topics failed: #{Exception.message(e)}")
      []
  end

  defp close_decided_stuck_items(topics_by_id) do
    AddressBoard.all()
    |> stuck_topic_items_to_close(topics_by_id)
    |> Enum.each(fn {id, status, resolution} ->
      AddressBoard.record_decision(id, status, %{
        "resolution" => resolution,
        "decided_by" => "curiosity_loop:stuck-closer"
      })
    end)
  end

  @spec escalation_source_id(String.t() | map()) :: String.t()
  def escalation_source_id(subject) when is_binary(subject),
    do: "sweep-escalation:" <> hash(subject)

  def escalation_source_id(subject) when is_map(subject),
    do: "sweep-escalation:" <> hash(subject_text(subject))

  @subject_key_order [:reason, :tool_name, :actor_id]

  @doc false
  def subject_text(subject) when is_map(subject) do
    if Enum.all?(Map.keys(subject), &is_atom/1) do
      known =
        for k <- @subject_key_order, Map.has_key?(subject, k), do: {k, Map.fetch!(subject, k)}

      rest =
        subject
        |> Map.drop(@subject_key_order)
        |> Enum.sort_by(fn {k, _} -> Atom.to_string(k) end)

      "%{" <> (inspect(known ++ rest) |> String.slice(1..-2//1)) <> "}"
    else
      inspect(subject)
    end
  end

  defp hash(str) do
    :crypto.hash(:sha256, str) |> Base.encode16(case: :lower) |> String.slice(0, 16)
  end

  @spec build_escalation_attrs(map()) :: map()
  def build_escalation_attrs(%{subject: subject}) do
    subject_text = describe_subject(subject)

    %{
      "title" => "Governance escalation: #{String.slice(subject_text, 0, 120)}",
      "role" => "user",
      "channel" => "cron",
      "status" => "pending",
      "priority" => "normal",
      "source_id" => escalation_source_id(subject),
      "context" => "SystemSweep proposed an :escalate_human governance decision: #{subject_text}",
      "next_step" =>
        "Decide on the board (no ledger decision exists for this; the sweep's own closer ends a pair it stops seeing): #{subject_text}",
      "tags" => ["crane", "system-sweep", "governance", "self-improvement"]
    }
    |> Map.merge(subject_fields(subject))
  end

  defp subject_fields(%{actor_id: a, tool_name: t}) when is_binary(a) and is_binary(t),
    do: %{"subject_actor" => a, "subject_tool" => t}

  defp subject_fields(_), do: %{}

  defp describe_subject(subject) when is_binary(subject), do: subject
  defp describe_subject(%{"reason" => reason}), do: reason
  defp describe_subject(subject) when is_map(subject), do: inspect(subject)
  defp describe_subject(subject), do: inspect(subject)

  @spec escalation_items_to_create([map()], [map()]) :: [map()]
  def escalation_items_to_create(proposals, pending_items) do
    pending_source_ids =
      pending_items
      |> Enum.reject(&(AddressBoard.terminal_status?(&1["status"]) and &1["provisional"] != true))
      |> pending_source_ids()

    proposals
    |> Enum.filter(&(&1.decision_type == :escalate_human))
    |> Enum.map(&build_escalation_attrs/1)
    |> Enum.reject(&MapSet.member?(pending_source_ids, &1["source_id"]))
  end

  @spec sync_escalations([map()]) :: [map()]
  def sync_escalations(proposals) do
    pending_items = AddressBoard.all_pending()

    proposals
    |> escalation_items_to_create(pending_items)
    |> Enum.flat_map(&create_item/1)
  rescue
    e ->
      Logger.warning("[address_board_bridge] sync_escalations failed: #{Exception.message(e)}")
      []
  end

  defp pending_source_ids(pending_items) do
    pending_items
    |> Enum.map(&Map.get(&1, "source_id"))
    |> Enum.reject(&is_nil/1)
    |> MapSet.new()
  end

  defp create_item(attrs) do
    case AddressBoard.create(attrs) do
      {:ok, item} ->
        [item]

      {:error, reason} ->
        Logger.warning(
          "[address_board_bridge] create failed for source_id=#{attrs["source_id"]}: #{inspect(reason)}"
        )

        []
    end
  end
end
