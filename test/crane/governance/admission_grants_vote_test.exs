# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.AdmissionGrantsVoteTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.Admission

  setup do
    old_mode = Application.get_env(:crane, :graph_patch_mode)
    Application.put_env(:crane, :graph_patch_mode, :enforce)
    Crane.Auditor.Docket.reset()

    on_exit(fn ->
      if old_mode,
        do: Application.put_env(:crane, :graph_patch_mode, old_mode),
        else: Application.delete_env(:crane, :graph_patch_mode)

      Crane.Auditor.Docket.reset()
    end)

    :ok
  end

  test "a parked module-less specialist, admitted by the orchestrator with no options at all, is a voter in every predicate — and its endorsement counts" do
    id = "parity-specialist-#{System.unique_integer([:positive])}"
    target = "parity-endorsed-#{System.unique_integer([:positive])}"
    initiative = "parity-initiative-#{System.unique_integer([:positive])}"

    {:ok, _} =
      EDS.create_actor(
        id,
        %{
          status: "shadow",
          capabilities: ["parity-probe"],
          neighborhood: [],
          agency_level: 0,
          agency_votes: %{target => 1},
          votes: %{initiative => 1}
        },
        "A parked specialist."
      )

    {:ok, _} =
      EDS.create_actor(
        target,
        %{status: "active", capabilities: [], neighborhood: [], agency_level: 0},
        "x"
      )

    on_exit(fn ->
      for a <- [id, target] do
        EDS.deregister(a)
        File.rm_rf(Path.join(EDS.actors_root(), a))
      end
    end)

    assert %{yes: 0, active_actors: before} = EDS.vote_tally()[initiative]
    refute Crane.Auditor.Scope.voter?(id)

    assert {:ok, %{route: :direct, admitted: true}} =
             Admission.admit(id, "orchestrator:engine", reason: "parity")

    soul = EDS.get_soul(id)
    assert to_string(soul.status) == "active"
    assert soul.agency_level == 1
    assert Crane.Auditor.Scope.voter?(id)
    assert %{yes: 1, active_actors: now} = EDS.vote_tally()[initiative]
    assert now == before + 1
    assert EDS.tally_agency(target) == 1
    refute File.read!(Path.join([EDS.actors_root(), id, "soul.md"])) =~ "franchise"
  end
end
