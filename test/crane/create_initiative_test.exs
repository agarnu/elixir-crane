# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.CreateInitiativeTest do
  @moduledoc false
  use ExUnit.Case, async: false

  @moduletag :tmp_dir

  alias Crane.{ExpertiseDirectoryServer, Initiative, Initiatives}
  alias Crane.Tools.CreateInitiative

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

    %{path: path}
  end

  defp restart_store(path \\ nil) do
    if path, do: Application.put_env(:crane, :initiatives_path, path)
    Supervisor.terminate_child(Crane.Supervisor, Crane.Initiatives)
    {:ok, _pid} = Supervisor.restart_child(Crane.Supervisor, Crane.Initiatives)
    :ok
  end

  test "end-to-end: tool call produces a persisted :drafting initiative with attribution" do
    assert {:ok, result} =
             CreateInitiative.execute(%{
               "goal" => "Wire the MCP channel end-to-end",
               "rationale" => "mcp_server_enabled is false — channel exists but is stubbed",
               "summary" => "MCP endpoint code exists; flag off.",
               "created_by" => "curiosity-loop",
               "__job_id__" => "job-ci-test-1"
             })

    assert %{initiative_id: id, status: "drafting", created_by: "curiosity-loop"} = result

    assert %Initiative{status: :drafting, goal: "Wire the MCP channel end-to-end"} =
             initiative = Initiatives.get(id)

    assert initiative.summary == "MCP endpoint code exists; flag off."
    assert [entry] = initiative.history
    assert entry["type"] == "created"
    assert entry["created_by"] == "curiosity-loop"
    assert entry["job_id"] == "job-ci-test-1"
    assert entry["text"] =~ "mcp_server_enabled"
  end

  test "created_by falls back to the payload's __actor_id__" do
    assert {:ok, %{initiative_id: id, created_by: "engineer"}} =
             CreateInitiative.execute(%{
               "goal" => "Some goal",
               "rationale" => "some observed need",
               "__actor_id__" => "engineer"
             })

    assert [entry] = Initiatives.get(id).history
    assert entry["created_by"] == "engineer"
  end

  test "missing or empty required params are schema errors, nothing persisted" do
    before_count = length(Initiatives.list())

    assert {:error, :schema, _} = CreateInitiative.execute(%{})
    assert {:error, :schema, _} = CreateInitiative.execute(%{"goal" => "x"})

    assert {:error, :schema, _} =
             CreateInitiative.execute(%{"goal" => "  ", "rationale" => "why"})

    assert {:error, :schema, _} =
             CreateInitiative.execute(%{"goal" => "x", "rationale" => ""})

    assert length(Initiatives.list()) == before_count
  end

  test "registered as a builtin tool-actor, dispatchable by underscored name" do
    assert {:direct, "create-initiative", Crane.Tools.CreateInitiative} =
             ExpertiseDirectoryServer.dispatch("create_initiative")
  end

  test "channel posture: curiosity_loop/engineer allowed; telegram/mcp denied" do
    refute ExpertiseDirectoryServer.channel_denied?("curiosity_loop", "create_initiative")
    refute ExpertiseDirectoryServer.channel_denied?("engineer", "create_initiative")
    assert ExpertiseDirectoryServer.channel_denied?("telegram", "create_initiative")
    assert ExpertiseDirectoryServer.channel_denied?("mcp", "create_initiative")
  end
end
