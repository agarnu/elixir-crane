# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.BootstrapTest do
  @moduledoc false
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Crane.{Bootstrap, ExpertiseDirectoryServer, Initiative, Initiatives}

  setup %{tmp_dir: tmp_dir} do
    original_path = Application.get_env(:crane, :initiatives_path)

    on_exit(fn ->
      if original_path,
        do: Application.put_env(:crane, :initiatives_path, original_path),
        else: Application.delete_env(:crane, :initiatives_path)

      restart_store()
    end)

    path = Path.join(tmp_dir, "initiatives.json")
    :ok = restart_store(path)
    :ok = Crane.LlmBudget.disarm()

    %{path: path}
  end

  defp restart_store(path \\ nil) do
    if path, do: Application.put_env(:crane, :initiatives_path, path)
    Supervisor.terminate_child(Crane.Supervisor, Crane.Initiatives)
    {:ok, _pid} = Supervisor.restart_child(Crane.Supervisor, Crane.Initiatives)
    :ok
  end

  test "inventory reflects the real directory and real config" do
    inv = Bootstrap.inventory()
    assert inv.actors.total > 0
    assert "create-initiative" in inv.tools
    assert "spawn-actor" in inv.tools
    assert "bootstrap-scan" in inv.tools

    assert inv.planes.curiosity_loop_mode ==
             Application.get_env(:crane, :curiosity_loop_mode, :observe)

    assert inv.channels.mcp_server_enabled ==
             Application.get_env(:crane, :mcp_server_enabled, false)

    assert %{enabled: false} = inv.llm_budget
    assert inv.initiatives.total == 0
  end

  test "detect_gaps finds the genuine gaps of the current system state" do
    gap_ids = Bootstrap.detect_gaps() |> Enum.map(& &1.id)
    assert "mcp_channel_stubbed" in gap_ids
    assert "no_initiatives" in gap_ids
    assert "llm_budget_disarmed" in gap_ids

    for gap <- Bootstrap.detect_gaps() do
      assert is_binary(gap.evidence) and gap.evidence != ""
      assert is_binary(gap.proposed_goal) and gap.proposed_goal != ""
      assert gap.severity in [:high, :medium, :low]
    end
  end

  test "kickstart turns real gaps into real drafting initiatives + topics, and is marker-deduplicated" do
    summary = Bootstrap.kickstart(created_by: "bootstrap-test")

    assert summary.gaps_detected > 0
    assert summary.initiatives_created != []
    assert summary.failed == []
    assert length(summary.topics_added) == length(summary.initiatives_created)

    for id <- summary.initiatives_created do
      assert %Initiative{status: :drafting, goal: "[bootstrap:" <> _} =
               initiative = Initiatives.get(id)

      assert [entry] = initiative.history
      assert entry["type"] == "created"
      assert entry["created_by"] == "bootstrap-test"
      assert entry["text"] != ""
    end

    second = Bootstrap.kickstart(created_by: "bootstrap-test")
    assert "mcp_channel_stubbed" in second.skipped_existing
    assert "llm_budget_disarmed" in second.skipped_existing
    third = Bootstrap.kickstart(created_by: "bootstrap-test")
    assert third.initiatives_created == []
    assert third.gaps_detected == length(third.skipped_existing)
  end

  test "generic mode attaches onboarding open questions exactly once" do
    first = Bootstrap.kickstart(created_by: "bootstrap-test", mode: :generic)
    assert first.onboarding_questions_attached > 0

    onboarding =
      Enum.find(Initiatives.list(), &String.starts_with?(&1.goal, "[bootstrap:onboarding]"))

    assert onboarding, "onboarding initiative should exist after generic kickstart"
    assert onboarding.status == :drafting
    assert length(onboarding.open_questions) == first.onboarding_questions_attached
    assert Enum.any?(onboarding.open_questions, &(&1["text"] =~ "primary user"))

    for q <- onboarding.open_questions do
      assert q["priority"] == "non_blocking"
      assert is_binary(q["default_action"]) and q["default_action"] != ""
    end

    second = Bootstrap.kickstart(created_by: "bootstrap-test", mode: :generic)
    assert second.onboarding_questions_attached == 0

    reloaded =
      Enum.find(Initiatives.list(), &String.starts_with?(&1.goal, "[bootstrap:onboarding]"))

    assert length(reloaded.open_questions) == length(onboarding.open_questions)
  end

  test "bootstrap_scan tool: dispatchable, engineer-only channel posture, actions work" do
    assert {:direct, "bootstrap-scan", Crane.Tools.BootstrapScan} =
             ExpertiseDirectoryServer.dispatch("bootstrap_scan")

    refute ExpertiseDirectoryServer.channel_denied?("engineer", "bootstrap_scan")

    for channel <- ["telegram", "mcp", "curiosity_loop"] do
      assert ExpertiseDirectoryServer.channel_denied?(channel, "bootstrap_scan"),
             "bootstrap_scan unexpectedly allowed on #{channel}"
    end

    assert {:ok, %{gaps: gaps, count: count}} =
             Crane.Tools.BootstrapScan.execute(%{"action" => "gaps"})

    assert count == length(gaps)

    assert {:ok, %{questions: questions}} =
             Crane.Tools.BootstrapScan.execute(%{"action" => "onboarding"})

    assert questions != []

    assert {:error, :schema, _} = Crane.Tools.BootstrapScan.execute(%{"action" => "nope"})
    assert {:error, :schema, _} = Crane.Tools.BootstrapScan.execute(%{})
  end
end
