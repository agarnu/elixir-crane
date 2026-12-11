# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.GovernanceBoardToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{CouncilServer, PipelineServer}
  alias Crane.ToolRunner
  alias Crane.Tools.GovernanceBoard

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp job_for(actor) do
    job_id = uid("gov-board-job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "governance_board test"})
    job_id
  end

  test "governance_board resolves via the hyphenated builtin actor id" do
    assert GovernanceBoard = EDS.resolve_tool_module("governance_board")
    assert "governance_board" in EDS.list_tools()
    assert {:direct, "governance-board", GovernanceBoard} = EDS.dispatch("governance-board")
  end

  test "identity is fail-closed: no job, no board" do
    assert {:error, :unattributable, _} = GovernanceBoard.execute(%{})

    assert {:error, :unattributable, _} =
             GovernanceBoard.execute(%{"__job_id__" => uid("never-registered")})
  end

  test "the board shows in-scope pipelines and declared topics, tracking the caller's own record" do
    actor = uid("gb-voter")
    outsider_scope_actor = uid("gb-other")
    job_id = job_for(actor)

    {:ok, mine} =
      PipelineServer.propose(PipelineServer, :test, "board visibility test", "test-suite",
        threshold: {:quorum, %{rule: :simple_majority, required: 2}},
        scope: %{
          descriptor: %{"roster" => [actor, outsider_scope_actor]},
          member?: fn a -> a in [actor, outsider_scope_actor] end
        }
      )

    {:ok, theirs} =
      PipelineServer.propose(PipelineServer, :test, "board exclusion test", "test-suite",
        threshold: {:quorum, %{rule: :simple_majority, required: 1}},
        scope: %{
          descriptor: %{"arbiter" => outsider_scope_actor},
          member?: fn a -> a == outsider_scope_actor end
        }
      )

    topic_id = uid("gb-topic")

    :ok =
      CouncilServer.declare_topic(CouncilServer, topic_id,
        question: "Board test: keep or change?",
        stances: ["keep", "change"],
        declared_by: "test-suite"
      )

    assert {:ok, board} = ToolRunner.call(job_id, "governance_board", %{})
    assert board.actor == actor

    ids = Enum.map(board.pipelines, & &1.id)
    assert mine.id in ids
    refute theirs.id in ids

    mine_entry = Enum.find(board.pipelines, &(&1.id == mine.id))
    assert mine_entry.status == "open"
    assert mine_entry.my_position == nil

    topic_entry = Enum.find(board.topics, &(&1.id == topic_id))
    assert topic_entry.question == "Board test: keep or change?"
    assert topic_entry.stances == ["keep", "change"]
    assert [%{scope: "global", my_stance: nil, tally: tally}] = topic_entry.scopes
    assert tally.participants == 0
    assert Enum.any?(board.topics, &(&1.id == "governance-stance"))
    {:ok, _} = PipelineServer.position(PipelineServer, mine.id, actor, :assent)
    :ok = CouncilServer.cast(CouncilServer, topic_id, actor, "keep", [])

    assert {:ok, board2} = ToolRunner.call(job_id, "governance_board", %{})

    mine_entry2 = Enum.find(board2.pipelines, &(&1.id == mine.id))
    assert mine_entry2.status == "open"
    assert mine_entry2.my_position == "assent"
    assert mine_entry2.assent == 1

    topic_entry2 = Enum.find(board2.topics, &(&1.id == topic_id))
    assert [%{scope: "global", my_stance: "keep", tally: tally2}] = topic_entry2.scopes
    assert tally2.participants == 1
    assert tally2.mode == "keep"
    {:ok, _} = PipelineServer.position(PipelineServer, mine.id, outsider_scope_actor, :assent)

    {:ok, _} =
      PipelineServer.position(PipelineServer, theirs.id, outsider_scope_actor, :assent)
  end

  test "a resolved pipeline drops off the board" do
    actor = uid("gb-done")
    job_id = job_for(actor)

    {:ok, p} =
      PipelineServer.propose(PipelineServer, :test, "board closure test", "test-suite",
        threshold: {:quorum, %{rule: :simple_majority, required: 1}},
        scope: %{descriptor: %{"arbiter" => actor}, member?: fn a -> a == actor end}
      )

    {:ok, board} = GovernanceBoard.execute(%{"__job_id__" => job_id})
    assert Enum.any?(board.pipelines, &(&1.id == p.id))

    {:ok, %{status: :passed}} = PipelineServer.position(PipelineServer, p.id, actor, :assent)

    {:ok, board2} = GovernanceBoard.execute(%{"__job_id__" => job_id})
    refute Enum.any?(board2.pipelines, &(&1.id == p.id))
  end
end
