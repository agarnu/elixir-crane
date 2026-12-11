# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GroupRescopeTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Governance.{GroupRescope, Pipeline, PipelineServer}
  alias Crane.GroupsServer

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  setup do
    pipelines = start_supervised!({PipelineServer, name: nil})
    {:ok, groups} = GroupsServer.start_link(name: nil, sweep_interval_ms: 0)
    %{opts: [pipelines: pipelines, groups: groups], pipelines: pipelines, groups: groups}
  end

  defp cross_group!(groups, [creator | rest]) do
    id = uid("g")

    :ok =
      GroupsServer.form(groups, id, %{
        name: "G #{id}",
        created_by: creator,
        planes: ["p1", "p2"],
        cross_plane: true
      })

    Enum.each(rest, fn m -> :ok = GroupsServer.join(groups, id, m) end)
    id
  end

  defp pass!(pipelines, pipeline_id, voters) do
    Enum.map(voters, fn
      {actor, alt} ->
        {:ok, p} =
          PipelineServer.position(pipelines, pipeline_id, actor, :assent, alternative: alt)

        p

      actor ->
        {:ok, p} = PipelineServer.position(pipelines, pipeline_id, actor, :assent)
        p
    end)
    |> List.last()
  end

  describe "propose_for_dissolution/3" do
    test "opens a majority-of-roster pipeline on the frozen, drift-watched roster",
         %{opts: opts, groups: groups} do
      id = cross_group!(groups, ["ada", "bob", "cleo"])

      {:ok, p} =
        GroupRescope.propose_for_dissolution(
          id,
          "p1",
          Keyword.merge(opts, remaining_live_planes: ["p2"], reason: "plane_dissolved")
        )

      assert %Pipeline{kind: :group_rescope, status: :open} = p
      assert p.subject["group"] == id
      assert p.subject["plane"] == "p1"
      assert p.subject["action"] == "rescope_or_dissolve"
      assert p.subject["remaining_planes"] == ["p2"]
      assert p.subject["roster_size"] == 3
      assert p.proposed_by == "system:plane_dissolution"
      assert Enum.sort(p.alternatives) == ["dissolve", "rescope"]
      assert p.threshold == {:quorum, %{rule: :simple_majority, required: 2}}

      d = p.scope.descriptor
      assert d["resolver"] == "group_members"
      assert d["electorate"] == "roster"
      assert d["group"] == id
      assert Enum.sort(d["roster"]) == ["ada", "bob", "cleo"]
      refute Map.has_key?(d, "arbiter")

      assert {:error, :not_in_scope} =
               PipelineServer.position(opts[:pipelines], p.id, "stranger", :assent)

      group = GroupsServer.get(groups, id)
      assert group.status == :open
      assert Enum.sort(group.planes) == ["p1", "p2"]
    end

    test "a roster of ONE can decide its own group's fate (no election minimum)",
         %{opts: opts, groups: groups} do
      id = cross_group!(groups, ["ada"])
      assert {:ok, %Pipeline{}} = GroupRescope.propose_for_dissolution(id, "p1", opts)
    end

    test "refusals: unknown group, dead group, duplicate ballot", %{opts: opts, groups: groups} do
      assert {:error, {:unknown_group, "ghost"}} =
               GroupRescope.propose_for_dissolution("ghost", "p1", opts)

      dead = cross_group!(groups, ["ada"])
      :ok = GroupsServer.dissolve(groups, dead, reason: "test")

      assert {:error, {:group_not_live, :dissolved}} =
               GroupRescope.propose_for_dissolution(dead, "p1", opts)

      id = cross_group!(groups, ["ada", "bob"])
      {:ok, open} = GroupRescope.propose_for_dissolution(id, "p1", opts)

      assert {:error, {:vote_already_open, open_id}} =
               GroupRescope.propose_for_dissolution(id, "p1", opts)

      assert open_id == open.id
    end

    test "a down groups server refuses instead of raising" do
      dead = spawn(fn -> :ok end)
      pipelines = start_supervised!({PipelineServer, name: nil}, id: :solo_pipelines)

      assert {:error, :groups_unavailable} =
               GroupRescope.propose_for_dissolution("any", "p1",
                 pipelines: pipelines,
                 groups: dead
               )
    end
  end

  describe "enact/2" do
    test "bare assents read as rescope: the dead plane is dropped, the group lives",
         %{opts: opts, groups: groups} do
      id = cross_group!(groups, ["ada", "bob"])
      {:ok, p} = GroupRescope.propose_for_dissolution(id, "p1", opts)
      assert {:error, {:not_passed, :open}} = GroupRescope.enact(p.id, opts)

      %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])

      assert {:ok, %{applied: :rescoped, dropped_plane: "p1"}} = GroupRescope.enact(p.id, opts)

      group = GroupsServer.get(groups, id)
      assert group.status == :open
      assert group.planes == ["p2"]
      refute group.cross_plane
      assert {:error, :already_enacted} = GroupRescope.enact(p.id, opts)
    end

    test "an explicit dissolve majority tears the group down and notifies the roster",
         %{opts: opts, groups: groups} do
      id = cross_group!(groups, ["ada", "bob", "cleo"])
      {:ok, p} = GroupRescope.propose_for_dissolution(id, "p1", opts)

      %{status: :passed} =
        pass!(opts[:pipelines], p.id, [{"ada", "dissolve"}, {"bob", "dissolve"}])

      me = self()

      seam =
        Keyword.put(opts, :notify_fn, fn actors, type, fact, reason ->
          send(me, {:notified, actors, type, fact, reason})
        end)

      assert {:ok, %{applied: :dissolved, members_notified: 3}} = GroupRescope.enact(p.id, seam)
      assert GroupsServer.get(groups, id).status == :dissolved

      assert_received {:notified, actors, "group_dissolved", fact, reason}
      assert Enum.sort(actors) == ["ada", "bob", "cleo"]
      assert fact =~ id
      assert reason =~ "p1"
    end

    test "a mixed pass without a strict dissolve majority reads as rescope",
         %{opts: opts, groups: groups} do
      id = cross_group!(groups, ["ada", "bob", "cleo", "dan"])
      {:ok, p} = GroupRescope.propose_for_dissolution(id, "p1", opts)

      resolved =
        pass!(opts[:pipelines], p.id, [{"ada", "dissolve"}, "bob", {"cleo", "rescope"}])

      assert resolved.status == :passed
      refute GroupRescope.dissolve_outcome?(resolved)

      assert {:ok, %{applied: :rescoped}} = GroupRescope.enact(p.id, opts)
      assert GroupsServer.get(groups, id).planes == ["p2"]
    end

    test "the dissolve recount is one-actor-one-vote — re-casts don't stack",
         %{opts: opts, groups: groups} do
      id = cross_group!(groups, ["ada", "bob", "cleo", "dan"])
      {:ok, p} = GroupRescope.propose_for_dissolution(id, "p1", opts)

      {:ok, _} =
        PipelineServer.position(opts[:pipelines], p.id, "ada", :assent, alternative: "dissolve")

      {:ok, _} =
        PipelineServer.position(opts[:pipelines], p.id, "ada", :assent, alternative: "dissolve")

      {:ok, _} =
        PipelineServer.position(opts[:pipelines], p.id, "ada", :assent, alternative: "dissolve")

      {:ok, _} =
        PipelineServer.position(opts[:pipelines], p.id, "bob", :assent, alternative: "rescope")

      {:ok, resolved} =
        PipelineServer.position(opts[:pipelines], p.id, "cleo", :assent, alternative: "rescope")

      assert resolved.status == :passed
      refute GroupRescope.dissolve_outcome?(resolved)
    end

    test "benign refusals: already rescoped, group gone mid-vote",
         %{opts: opts, groups: groups} do
      id = cross_group!(groups, ["ada", "bob"])
      {:ok, p} = GroupRescope.propose_for_dissolution(id, "p1", opts)
      %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])
      :ok = GroupsServer.rescope(groups, id, "p1", by: "test", reason: "manual")

      assert {:ok, %{applied: :already_rescoped}} = GroupRescope.enact(p.id, opts)
      id2 = cross_group!(groups, ["ada", "bob"])
      {:ok, p2} = GroupRescope.propose_for_dissolution(id2, "p1", opts)
      %{status: :passed} = pass!(opts[:pipelines], p2.id, ["ada", "bob"])
      :ok = GroupsServer.dissolve(groups, id2, reason: "decay")

      assert {:ok, %{applied: {:group_already_gone, :dissolved}}} =
               GroupRescope.enact(p2.id, opts)
    end

    test "wrong-kind and unknown pipelines are refused", %{opts: opts} do
      assert {:error, :not_found} = GroupRescope.enact("nope", opts)

      {:ok, other} =
        PipelineServer.propose(opts[:pipelines], :other_kind, %{"x" => 1}, "ada",
          threshold: {:quorum, %{rule: :simple_majority, required: 1}}
        )

      assert {:error, :not_a_group_rescope_pipeline} = GroupRescope.enact(other.id, opts)
    end
  end

  test "tick/1 enacts passed, un-enacted pipelines and leaves the rest alone",
       %{opts: opts, groups: groups} do
    id = cross_group!(groups, ["ada", "bob"])
    {:ok, p} = GroupRescope.propose_for_dissolution(id, "p1", opts)

    assert %{enacted: 0} = GroupRescope.tick(opts)

    %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])

    assert %{enacted: 1} = GroupRescope.tick(opts)
    assert GroupsServer.get(groups, id).planes == ["p2"]
    assert %{enacted: 0} = GroupRescope.tick(opts)
  end

  test "tick/1 degrades to zero when the pipeline server is down" do
    dead = spawn(fn -> :ok end)
    assert %{enacted: 0} = GroupRescope.tick(pipelines: dead)
  end
end
