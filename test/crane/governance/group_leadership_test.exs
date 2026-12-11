# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.GroupLeadershipTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Governance.{GroupLeadership, Pipeline, PipelineServer}
  alias Crane.GroupsServer

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  setup do
    pipelines = start_supervised!({PipelineServer, name: nil})
    {:ok, groups} = GroupsServer.start_link(name: nil, sweep_interval_ms: 0)
    %{opts: [pipelines: pipelines, groups: groups], pipelines: pipelines, groups: groups}
  end

  defp group!(groups, [creator | rest]) do
    id = uid("g")
    :ok = GroupsServer.form(groups, id, %{name: "G #{id}", created_by: creator})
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

  defp opted_in!(id, opts) do
    {:ok, p} = GroupLeadership.propose_opt_in(id, "ada", opts)
    %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])
    {:ok, _} = GroupLeadership.enact(p.id, opts)
    p
  end

  defp led!(id, leader, opts) do
    opted_in!(id, opts)
    {:ok, e} = GroupLeadership.propose_election(id, leader, "ada", opts)
    %{status: :passed} = pass!(opts[:pipelines], e.id, ["ada", "bob"])
    {:ok, _} = GroupLeadership.enact(e.id, opts)
    e
  end

  describe "propose_opt_in/3" do
    test "opens a majority-of-roster pipeline on the frozen, drift-watched roster",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob", "cleo"])

      {:ok, p} = GroupLeadership.propose_opt_in(id, "ada", opts)

      assert %Pipeline{kind: :group_leadership_opt_in, status: :open} = p
      assert p.subject["group"] == id
      assert p.threshold == {:quorum, %{rule: :simple_majority, required: 2}}

      d = p.scope.descriptor
      assert d["electorate"] == "roster"
      assert d["resolver"] == "group_members"
      assert d["group"] == id
      assert Enum.sort(d["roster"]) == ["ada", "bob", "cleo"]
      refute Map.has_key?(d, "arbiter")

      assert {:error, :not_in_scope} =
               PipelineServer.position(opts[:pipelines], p.id, "stranger", :assent)
    end

    test "refusals: non-member, unknown group, roster of one, already opted in, duplicate ballot",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])

      assert {:error, {:not_a_member, "mallory"}} =
               GroupLeadership.propose_opt_in(id, "mallory", opts)

      assert {:error, {:unknown_group, "ghost"}} =
               GroupLeadership.propose_opt_in("ghost", "ada", opts)

      solo = group!(groups, ["ada"])
      assert {:error, {:roster_too_small, 2}} = GroupLeadership.propose_opt_in(solo, "ada", opts)

      {:ok, open} = GroupLeadership.propose_opt_in(id, "ada", opts)

      assert {:error, {:vote_already_open, open_id}} =
               GroupLeadership.propose_opt_in(id, "bob", opts)

      assert open_id == open.id

      %{status: :passed} = pass!(opts[:pipelines], open.id, ["ada", "bob"])
      {:ok, _} = GroupLeadership.enact(open.id, opts)

      assert {:error, :leadership_already_opted_in} =
               GroupLeadership.propose_opt_in(id, "ada", opts)
    end

    test "a passed opt-in enacts as leadership_opened, exactly once",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      {:ok, p} = GroupLeadership.propose_opt_in(id, "ada", opts)
      assert {:error, {:not_passed, :open}} = GroupLeadership.enact(p.id, opts)

      %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])

      assert {:ok, %{applied: :leadership_opened}} = GroupLeadership.enact(p.id, opts)
      assert GroupsServer.get(opts[:groups], id).leadership_opted_in
      assert {:error, :already_enacted} = GroupLeadership.enact(p.id, opts)
    end
  end

  describe "propose_election/4" do
    test "refused before an opt-in has passed; allowed after", %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])

      assert {:error, :leadership_not_opted_in} =
               GroupLeadership.propose_election(id, "bob", "ada", opts)

      opted_in!(id, opts)

      assert {:ok, %Pipeline{kind: :group_leader}} =
               GroupLeadership.propose_election(id, "bob", "ada", opts)
    end

    test "a passed election installs the winner as leader", %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      opted_in!(id, opts)

      {:ok, e} = GroupLeadership.propose_election(id, "bob", "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], e.id, ["ada", "bob"])

      assert {:ok, %{applied: :leader_elected, leader: "bob"}} = GroupLeadership.enact(e.id, opts)
      assert GroupsServer.leader_of(opts[:groups], id) == "bob"
      assert {:ok, ^id} = GroupsServer.assignment_authority(opts[:groups], "bob", "ada")
    end

    test "refused while a live mandate sits — rebuke is the challenge path",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      led!(id, "bob", opts)

      assert {:error, {:leader_sitting, "bob"}} =
               GroupLeadership.propose_election(id, "ada", "ada", opts)
    end

    test "candidates must come from the roster", %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      opted_in!(id, opts)

      assert {:error, {:candidate_not_a_member, ["mallory"]}} =
               GroupLeadership.propose_election(id, "mallory", "ada", opts)

      assert {:error, {:candidate_not_a_member, ["zed"]}} =
               GroupLeadership.propose_election(
                 id,
                 "bob",
                 "ada",
                 Keyword.put(opts, :rivals, ["zed"])
               )
    end

    test "rivals ride Pipeline alternatives, and the recount is one-actor-one-vote",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob", "cleo", "dan", "eve"])
      {:ok, p} = GroupLeadership.propose_opt_in(id, "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob", "cleo"])
      {:ok, _} = GroupLeadership.enact(p.id, opts)

      {:ok, e} =
        GroupLeadership.propose_election(id, "bob", "ada", Keyword.put(opts, :rivals, ["cleo"]))

      assert Enum.sort(e.alternatives) == ["bob", "cleo"]

      {:ok, _} =
        PipelineServer.position(opts[:pipelines], e.id, "ada", :assent, alternative: "bob")

      {:ok, _} =
        PipelineServer.position(opts[:pipelines], e.id, "ada", :assent, alternative: "bob")

      {:ok, _} =
        PipelineServer.position(opts[:pipelines], e.id, "dan", :assent, alternative: "cleo")

      {:ok, resolved} =
        PipelineServer.position(opts[:pipelines], e.id, "eve", :assent, alternative: "cleo")

      assert resolved.status == :passed
      assert GroupLeadership.election_winner(resolved) == "cleo"

      assert {:ok, %{leader: "cleo"}} = GroupLeadership.enact(e.id, opts)
      assert GroupsServer.leader_of(opts[:groups], id) == "cleo"
    end

    test "a bare assent counts for the proposed candidate", %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      opted_in!(id, opts)

      {:ok, e} = GroupLeadership.propose_election(id, "bob", "ada", opts)
      resolved = pass!(opts[:pipelines], e.id, ["ada", "bob"])

      assert GroupLeadership.election_winner(resolved) == "bob"
    end
  end

  describe "propose_no_confidence/3" do
    test "requires a sitting leader, and is then always open", %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      opted_in!(id, opts)

      assert {:error, :no_leader} = GroupLeadership.propose_no_confidence(id, "ada", opts)

      {:ok, e} = GroupLeadership.propose_election(id, "bob", "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], e.id, ["ada", "bob"])
      {:ok, _} = GroupLeadership.enact(e.id, opts)
      assert {:ok, r} = GroupLeadership.propose_no_confidence(id, "ada", opts)
      assert r.kind == :group_leader_rebuke
      assert r.subject["leader"] == "bob"
      assert r.alternatives == ["elect_replacement", "revert_to_open_democracy"]
    end

    test "replacement outcome: the seat is vacated, the role survives",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      led!(id, "bob", opts)

      {:ok, r} = GroupLeadership.propose_no_confidence(id, "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], r.id, ["ada", "bob"])

      assert {:ok, %{applied: :leader_rebuked}} = GroupLeadership.enact(r.id, opts)
      assert GroupsServer.leader_of(opts[:groups], id) == nil
      assert GroupsServer.get(opts[:groups], id).leadership_opted_in
      assert {:ok, _} = GroupLeadership.propose_election(id, "ada", "bob", opts)
    end

    test "revert outcome: the role is abolished, back to open democracy + stigmergy",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob", "cleo"])
      {:ok, p} = GroupLeadership.propose_opt_in(id, "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])
      {:ok, _} = GroupLeadership.enact(p.id, opts)
      {:ok, e} = GroupLeadership.propose_election(id, "bob", "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], e.id, ["ada", "bob"])
      {:ok, _} = GroupLeadership.enact(e.id, opts)

      {:ok, r} = GroupLeadership.propose_no_confidence(id, "ada", opts)

      %{status: :passed} =
        pass!(opts[:pipelines], r.id, [
          {"ada", "revert_to_open_democracy"},
          {"cleo", "revert_to_open_democracy"}
        ])

      assert {:ok, %{applied: :leadership_reverted}} = GroupLeadership.enact(r.id, opts)

      group = GroupsServer.get(opts[:groups], id)
      assert group.leader == nil
      refute group.leadership_opted_in

      assert {:error, :leadership_not_opted_in} =
               GroupLeadership.propose_election(id, "ada", "bob", opts)
    end

    test "a mixed pass without a revert majority reads as replacement",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob", "cleo"])
      {:ok, p} = GroupLeadership.propose_opt_in(id, "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])
      {:ok, _} = GroupLeadership.enact(p.id, opts)
      {:ok, e} = GroupLeadership.propose_election(id, "bob", "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], e.id, ["ada", "bob"])
      {:ok, _} = GroupLeadership.enact(e.id, opts)

      {:ok, r} = GroupLeadership.propose_no_confidence(id, "ada", opts)

      %{status: :passed} =
        pass!(opts[:pipelines], r.id, [
          {"ada", "elect_replacement"},
          {"cleo", "revert_to_open_democracy"}
        ])

      assert {:ok, %{applied: :leader_rebuked}} = GroupLeadership.enact(r.id, opts)
      assert GroupsServer.get(opts[:groups], id).leadership_opted_in
    end

    test "a seat that emptied mid-vote is a benign no-op, not an error",
         %{opts: opts, groups: groups} do
      id = group!(groups, ["ada", "bob"])
      led!(id, "bob", opts)

      {:ok, r} = GroupLeadership.propose_no_confidence(id, "ada", opts)
      %{status: :passed} = pass!(opts[:pipelines], r.id, ["ada", "bob"])
      :ok = GroupsServer.leave(opts[:groups], id, "bob")

      assert {:ok, %{applied: :seat_already_vacant}} = GroupLeadership.enact(r.id, opts)
    end
  end

  test "tick/1 enacts passed, un-enacted pipelines and leaves the rest alone",
       %{opts: opts, groups: groups} do
    id = group!(groups, ["ada", "bob"])
    {:ok, p} = GroupLeadership.propose_opt_in(id, "ada", opts)
    assert %{enacted: 0} = GroupLeadership.tick(opts)

    %{status: :passed} = pass!(opts[:pipelines], p.id, ["ada", "bob"])

    assert %{enacted: 1} = GroupLeadership.tick(opts)
    assert GroupsServer.get(opts[:groups], id).leadership_opted_in
    assert %{enacted: 0} = GroupLeadership.tick(opts)
  end

  test "tick/1 degrades to zero when the pipeline server is down" do
    dead = spawn(fn -> :ok end)
    assert %{enacted: 0} = GroupLeadership.tick(pipelines: dead)
  end

  test "a down groups server refuses the proposal instead of raising" do
    dead = spawn(fn -> :ok end)
    pipelines = start_supervised!({PipelineServer, name: nil}, id: :solo_pipelines)

    assert {:error, :groups_unavailable} =
             GroupLeadership.propose_opt_in("any", "ada", pipelines: pipelines, groups: dead)
  end
end
