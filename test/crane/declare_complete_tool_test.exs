# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DeclareCompleteToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.PipelineServer
  alias Crane.{GroupsServer, PhaseState}
  alias Crane.Tools.DeclareComplete

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp job_for(actor) do
    job_id = uid("dc-job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "declare_complete test"})
    job_id
  end

  test "declare_complete resolves via the hyphenated builtin id" do
    assert DeclareComplete = EDS.resolve_tool_module("declare_complete")
    assert "declare_complete" in EDS.list_tools()
    assert {:direct, "declare-complete", DeclareComplete} = EDS.dispatch("declare-complete")
  end

  test "no __job_id__ / unregistered job is unattributable" do
    assert {:error, :unattributable, msg} = DeclareComplete.execute(%{})
    assert msg =~ "__job_id__"

    assert {:error, :unattributable, _} =
             DeclareComplete.execute(%{"__job_id__" => uid("never-registered")})
  end

  test "a participant opens a completion ballot; voters are pointed at cast_position" do
    actor = uid("dc-actor")
    job_id = job_for(actor)
    scope = uid("dc-scope")

    {:ok, _} = PhaseState.mark(PhaseState, scope, actor, :exploration, :inferred)

    assert {:ok, result} =
             DeclareComplete.execute(%{
               "__job_id__" => job_id,
               "actor" => "somebody-else",
               "scope" => scope,
               "summary" => "probe finished"
             })

    assert result.opened
    assert result.kind == :work_complete
    assert result.scope == scope
    assert result.electorate == [actor]
    assert result.required == 1
    assert result.next_step =~ "cast_position"
    assert result.note =~ "ignored"

    p = PipelineServer.get(result.pipeline)
    assert p.subject["proposed_by"] == actor
    assert p.subject["summary"] == "probe finished"
  end

  test "scope defaults to the job's own dispatch scope (job id without a worker)" do
    actor = uid("dc-actor")
    job_id = job_for(actor)
    {:ok, _} = PhaseState.mark(PhaseState, job_id, actor, :exploration, :inferred)

    assert {:ok, result} = DeclareComplete.execute(%{"__job_id__" => job_id})
    assert result.scope == job_id
  end

  test "a non-participant gets the refusal, not a ballot" do
    actor = uid("dc-outsider")
    job_id = job_for(actor)
    scope = uid("dc-scope")

    {:ok, _} = PhaseState.mark(PhaseState, scope, uid("someone"), :exploration, :inferred)

    assert {:error, msg} = DeclareComplete.execute(%{"__job_id__" => job_id, "scope" => scope})
    assert msg =~ "not marked in this phase scope"
  end

  test "the group arm is gated on :groups_enabled; the scope arm is not" do
    prev = Application.get_env(:crane, :groups_enabled)
    Application.put_env(:crane, :groups_enabled, false)

    on_exit(fn ->
      if prev != nil,
        do: Application.put_env(:crane, :groups_enabled, prev),
        else: Application.delete_env(:crane, :groups_enabled)
    end)

    actor = uid("dc-actor")
    job_id = job_for(actor)

    assert {:error, msg} =
             DeclareComplete.execute(%{"__job_id__" => job_id, "group" => "any-group"})

    assert msg =~ ":groups_enabled"
    assert msg =~ "omit the 'group' param"
  end

  test "a member of a leaderless group falls through to a roster ballot" do
    prev = Application.get_env(:crane, :groups_enabled)
    Application.put_env(:crane, :groups_enabled, true)

    on_exit(fn ->
      if prev != nil,
        do: Application.put_env(:crane, :groups_enabled, prev),
        else: Application.delete_env(:crane, :groups_enabled)
    end)

    actor = uid("dc-member")
    other = uid("dc-member")
    job_id = job_for(actor)
    group = uid("dc-g")
    scope = uid("dc-scope")

    :ok = GroupsServer.form(GroupsServer, group, %{name: "G #{group}", created_by: actor})
    :ok = GroupsServer.join(GroupsServer, group, other)
    {:ok, _} = PhaseState.mark(PhaseState, scope, actor, :exploration, :inferred)

    assert {:ok, result} =
             DeclareComplete.execute(%{
               "__job_id__" => job_id,
               "group" => group,
               "scope" => scope
             })

    assert result.opened
    assert Enum.sort(result.electorate) == Enum.sort([actor, other])
    assert result.required == 2

    p = PipelineServer.get(result.pipeline)
    assert p.scope.descriptor["resolver"] == "group_members"
    assert p.subject["group"] == group
    assert PhaseState.completion(PhaseState, scope) == nil
  end
end
