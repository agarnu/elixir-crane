# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Tools.CapabilityRequestTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.Governance.{PipelineServer, SpawnProposal}
  alias Crane.Mandate.Gate
  alias Crane.Needs.SpawnPolicy
  alias Crane.Tools.{CapabilityRequest, FindCapability}

  setup do
    old = Application.fetch_env(:crane, :spawn_proposal_emitter)
    Application.put_env(:crane, :spawn_proposal_emitter, fn _, _, _ -> :ok end)
    SpawnPolicy.reset()

    on_exit(fn ->
      case old do
        {:ok, v} -> Application.put_env(:crane, :spawn_proposal_emitter, v)
        :error -> Application.delete_env(:crane, :spawn_proposal_emitter)
      end

      SpawnPolicy.reset()

      PipelineServer.list()
      |> Enum.filter(&(&1.kind == :actor_spawn and &1.status == :open))
      |> Enum.each(&PipelineServer.withdraw(PipelineServer, &1.id, "test", "cleanup"))
    end)

    :ok
  end

  defp job!(actor \\ "cr-probe", channel \\ "engineer") do
    id = "cr-job-#{System.unique_integer([:positive])}"

    ContextBuffer.register_job(id, %{
      goal: "capability request test",
      channel: channel,
      actor_id: actor
    })

    ContextBuffer.get_job_meta(id)
    id
  end

  defp run(params, job), do: CapabilityRequest.execute(Map.merge(params, %{"__job_id__" => job}))

  describe "check → file: insist / replicate / append, one record" do
    test "the verbs, on one need filed under three spellings" do
      need = "zz-inversion-#{System.unique_integer([:positive])}"
      j1 = job!()
      j2 = job!()

      assert {:ok, %{on_file: nil}} = run(%{"action" => "check", "capability" => need}, j1)

      assert {:ok, %{relation: "new", joined: nil}} =
               run(%{"action" => "file", "capability" => need}, j1)

      assert {:ok, %{relation: "insist"}} =
               run(%{"action" => "file", "capability" => need <> "s"}, j1)

      assert {:ok, %{relation: "replicate", joined: ^need}} =
               run(%{"action" => "file", "capability" => "#{need} colours"}, j2)

      assert {:ok, %{relation: "append", on_file: rec}} =
               run(
                 %{
                   "action" => "file",
                   "capability" => need,
                   "context" => "I needed a negative of a scan"
                 },
                 j2
               )

      assert rec.jobs == 2
      assert need in rec.spellings

      assert {:ok, %{on_file: nil}} =
               run(
                 %{
                   "action" => "check",
                   "capability" => "zz-sepia-#{System.unique_integer([:positive])}"
                 },
                 j1
               )
    end

    test "capability is required, action is validated" do
      assert {:error, :schema, _} = run(%{"action" => "file"}, job!())
      assert {:error, :schema, _} = run(%{"action" => "spawn", "capability" => "x"}, job!())
    end
  end

  describe "propose" do
    test "without the form: the blank questionnaire, and nothing is opened" do
      assert {:ok, %{proposed: false, questionnaire: q}} =
               run(%{"action" => "propose", "capability" => "colour inversion"}, job!())

      assert Enum.map(q, & &1.name) == Enum.map(SpawnProposal.questionnaire(), & &1.name)
    end

    test "an incomplete form comes back with every problem" do
      assert {:error, :schema, msg} =
               run(
                 %{
                   "action" => "propose",
                   "capability" => "colour inversion",
                   "form" => %{"purpose" => "x"}
                 },
                 job!()
               )

      assert msg =~ "actor_id is required" and msg =~ "acceptance_goal is required"
    end
  end

  describe "reach — check/file on every channel, propose only where a petition can be opened" do
    test "static: the tool is on telegram's and engineer's catalog floor" do
      assert Crane.Permissions.static_allowed?("telegram", "capability_request")
      assert Crane.Permissions.static_allowed?("engineer", "capability_request")
    end

    test "propose is locked at :governance_petition — denied on telegram, admitted on engineer" do
      tg =
        Gate.decide(
          "capability_request",
          %{"action" => "propose", "capability" => "x"},
          %{channel: "telegram", principal: "concierge"},
          record: false
        )

      assert match?({:deny, _, _}, tg)

      sen =
        Gate.decide(
          "capability_request",
          %{"action" => "propose", "capability" => "x"},
          %{channel: "engineer", principal: "engineer"},
          record: false
        )

      refute match?({:deny, _, _}, sen)

      refute match?(
               {:deny, _, _},
               Gate.decide(
                 "capability_request",
                 %{"action" => "file", "capability" => "x"},
                 %{channel: "telegram", principal: "concierge"},
                 record: false
               )
             )
    end

    test "the reach audit is clean" do
      assert {:ok, %{undeclared: [], unmapped: []}} =
               Crane.Tool.ReachAudit.audit(CapabilityRequest)

      assert {:ok, %{observed: observed}} = Crane.Tool.ReachAudit.audit(CapabilityRequest)
      assert :governance_petition in observed
    end
  end

  describe "find_capability's miss seam checks the log before it files" do
    test "the second miss for the same need (another spelling, another job) carries the record" do
      base = "qqzx-unobtainium-#{System.unique_integer([:positive])}"
      {:ok, first} = FindCapability.execute(%{"capability" => base, "__job_id__" => job!()})
      refute Map.has_key?(first, :on_file)

      {:ok, second} =
        FindCapability.execute(%{"capability" => base <> "s", "__job_id__" => job!()})

      assert %{on_file: %{need: ^base, jobs: 2, note: note}} = second
      assert note =~ "already on file"
      assert Map.has_key?(second, :unresolved_need)
    end
  end
end
