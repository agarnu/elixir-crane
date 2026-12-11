# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ClaimTaskToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.AddressBoard
  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Tools.ClaimTask
  alias Crane.Tools.GovernanceBoard

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp job_for(actor) do
    job_id = uid("claim-task-job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "claim_task test"})
    job_id
  end

  defp board_item(attrs) do
    {:ok, item} =
      AddressBoard.create(
        Map.merge(
          %{
            "id" => uid("ct-item"),
            "title" => "test item",
            "role" => "actor",
            "channel" => "governance",
            "status" => "pending"
          },
          attrs
        )
      )

    item
  end

  test "claim_task resolves via the hyphenated builtin actor id" do
    assert ClaimTask = EDS.resolve_tool_module("claim_task")
    assert "claim_task" in EDS.list_tools()
    assert {:direct, "claim-task", ClaimTask} = EDS.dispatch("claim-task")
  end

  test "identity is fail-closed" do
    item = board_item(%{})

    assert {:error, :unattributable, _} = ClaimTask.execute(%{"item" => item["id"]})

    assert {:error, :unattributable, _} =
             ClaimTask.execute(%{"item" => item["id"], "__job_id__" => uid("never-registered")})
  end

  test "an unaddressed actor item is claimable (stigmergic mode); the claim is visible on the board" do
    actor = uid("ct-actor")
    job_id = job_for(actor)
    item = board_item(%{"next_step" => "do the thing"})

    assert {:ok, result} = ClaimTask.execute(%{"__job_id__" => job_id, "item" => item["id"]})
    assert result.claimed == true
    assert result.claimed_by == actor
    assert result.next_step == "do the thing"

    board = AddressBoard.get(item["id"])
    assert board["status"] == "in_progress"
    assert board["claimed_by"] == actor
  end

  test "an item addressed to me is claimable (assignment mode); one addressed to another is not" do
    actor = uid("ct-me")
    job_id = job_for(actor)

    mine = board_item(%{"addressee" => actor})
    theirs = board_item(%{"addressee" => uid("ct-somebody-else")})

    assert {:ok, %{claimed: true}} =
             ClaimTask.execute(%{"__job_id__" => job_id, "item" => mine["id"]})

    assert {:error, msg} = ClaimTask.execute(%{"__job_id__" => job_id, "item" => theirs["id"]})
    assert msg =~ "cannot intercept"
    assert AddressBoard.get(theirs["id"])["status"] == "pending"
  end

  test "non-actor roles (user, arbiter) are never claimable by actors" do
    job_id = job_for(uid("ct-grabby"))

    for role <- ["user", "arbiter"] do
      item = board_item(%{"role" => role})
      assert {:error, msg} = ClaimTask.execute(%{"__job_id__" => job_id, "item" => item["id"]})
      assert msg =~ "not actor work"
      assert AddressBoard.get(item["id"])["status"] == "pending"
    end
  end

  test "the second claimant loses the race and learns who won" do
    winner = uid("ct-winner")
    loser = uid("ct-loser")
    item = board_item(%{})

    assert {:ok, _} = ClaimTask.execute(%{"__job_id__" => job_for(winner), "item" => item["id"]})

    assert {:error, msg} =
             ClaimTask.execute(%{"__job_id__" => job_for(loser), "item" => item["id"]})

    assert msg =~ winner
    assert AddressBoard.get(item["id"])["claimed_by"] == winner
  end

  test "unknown items and bad params are clean errors" do
    job_id = job_for(uid("ct-lost"))

    assert {:error, msg} = ClaimTask.execute(%{"__job_id__" => job_id, "item" => uid("no-such")})
    assert msg =~ "not found"

    assert {:error, :schema, _} = ClaimTask.execute(%{"__job_id__" => job_id})
  end

  test "addressed_to_me surfaces items addressed to the calling actor by name" do
    actor = uid("gb-addressee")
    job_id = job_for(actor)

    mine = board_item(%{"addressee" => actor, "title" => "for you"})
    _other = board_item(%{"addressee" => uid("gb-not-me")})
    _broadcast = board_item(%{})

    assert {:ok, board} = GovernanceBoard.execute(%{"__job_id__" => job_id})
    assert [%{id: id, title: "for you"}] = board.addressed_to_me
    assert id == mine["id"]
  end

  test "compromise_work is relevance-filtered: global yes, other plane no, position-held yes" do
    actor = uid("gb-worker")
    job_id = job_for(actor)

    bridge_item = fn topic, scope ->
      board_item(%{
        "source_id" => "compromise-bridge:#{topic}:#{scope}",
        "context" => %{"topic" => topic, "scope" => scope, "stance" => "adopt"},
        "title" => "compromise #{topic}"
      })
    end

    global = bridge_item.(uid("gb-topic-g"), "global")
    foreign = bridge_item.(uid("gb-topic-f"), "plane:#{uid("gb-far-plane")}")
    held_topic = uid("gb-topic-held")
    held_scope = "plane:#{uid("gb-held-plane")}"

    :ok =
      Crane.Governance.CouncilServer.declare_topic(Crane.Governance.CouncilServer, held_topic,
        question: "does relevance follow held positions #{held_topic}?",
        stances: ["adopt", "reject"],
        scope_kind: :plane,
        declared_by: "test-suite"
      )

    :ok =
      Crane.Governance.CouncilServer.cast(
        Crane.Governance.CouncilServer,
        held_topic,
        actor,
        "adopt",
        scope: held_scope
      )

    held = bridge_item.(held_topic, held_scope)

    assert {:ok, board} = GovernanceBoard.execute(%{"__job_id__" => job_id})
    ids = Enum.map(board.compromise_work, & &1.id)

    assert global["id"] in ids
    assert held["id"] in ids
    refute foreign["id"] in ids
    held_summary = Enum.find(board.compromise_work, &(&1.id == held["id"]))
    assert held_summary.topic == held_topic
    assert held_summary.scope == held_scope
  end
end
