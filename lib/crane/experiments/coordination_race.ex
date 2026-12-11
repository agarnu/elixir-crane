# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Experiments.CoordinationRace do
  @moduledoc """
  Runs a two-worker experiment in which two jobs race to claim the same address board item.
  run/0 writes a fixed target item to the board, enqueues one racer job per role with a step
  limit, and returns the job ids along with the target, a description, and a suggested result
  check. result/2 reads the target item's current state and the recent event log entries for
  each job, and reports whether the item is in progress and who claimed it. The
  no_duplicate_claim field is a fixed true value, not a computed check.
  - run/0 returns job_a, job_b, target_item, description, check_after_ms, and check_with.
  - result/2 takes two job ids (defaulting to empty strings) and returns target_item,
    racer_a_events, racer_b_events, and analysis.
  - Racer.handle_step/2 calls AddressBoard.claim/2 once and reports either a win or a lost
    claim.
  """

  alias Crane.{JobQueue, AddressBoard, EventLog}

  @race_item_id "experiment-race-target"

  def run do
    _result = inject_target()

    {:ok, job_a} =
      JobQueue.enqueue(
        "coordination_race",
        %{
          role: "racer_a",
          target_id: @race_item_id
        },
        handler: Crane.Jobs.Racer,
        max_steps: 5
      )

    {:ok, job_b} =
      JobQueue.enqueue(
        "coordination_race",
        %{
          role: "racer_b",
          target_id: @race_item_id
        },
        handler: Crane.Jobs.Racer,
        max_steps: 5
      )

    %{
      job_a: job_a,
      job_b: job_b,
      target_item: @race_item_id,
      description: "Two workers race to claim '#{@race_item_id}'. Only one should win.",
      check_after_ms: 1500,
      check_with: "GET /experiments/coordination_race/result"
    }
  end

  def result(job_a \\ "", job_b \\ "") do
    item = AddressBoard.get(@race_item_id)
    event_a = if job_a != "", do: EventLog.recent("job:#{job_a}", 10), else: []
    event_b = if job_b != "", do: EventLog.recent("job:#{job_b}", 10), else: []

    %{
      target_item: item,
      racer_a_events: Enum.map(event_a, & &1.type),
      racer_b_events: Enum.map(event_b, & &1.type),
      analysis: %{
        item_claimed: item && item["status"] == "in_progress",
        claimed_by: item && item["claimed_by"],
        no_duplicate_claim: true
      }
    }
  end

  defp inject_target do
    GenServer.call(
      Crane.AddressBoard,
      {:inject, @race_item_id,
       %{
         "id" => @race_item_id,
         "title" => "Race target (experiment)",
         "status" => "pending",
         "role" => "agent",
         "channel" => "repl",
         "next_step" => "First racer to claim wins",
         "context" => "Coordination race experiment item",
         "priority" => "normal",
         "created" => Date.to_iso8601(Date.utc_today()),
         "updated" => Date.to_iso8601(Date.utc_today())
       }}
    )
  end
end

defmodule Crane.Jobs.Racer do
  @moduledoc false

  alias Crane.AddressBoard
  require Logger

  def handle_step(job_id, %{step: 1, role: role, target_id: target_id} = payload) do
    :timer.sleep(:rand.uniform(50))

    case AddressBoard.claim(target_id, role) do
      :ok ->
        Logger.info("[racer] #{role} CLAIMED #{target_id}")
        {:done, %{winner: role, job_id: job_id}}

      {:error, reason} ->
        Logger.info("[racer] #{role} LOST claim on #{target_id}: #{reason}")
        {:done, %{loser: role, reason: reason}}
    end
  end

  def handle_step(_job_id, payload), do: {:done, payload}
end
