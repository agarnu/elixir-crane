# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.AgencyTallyTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{AgencyTally, Pipeline, PipelineServer}

  @rationale_prefix "peer endorsements grant"

  setup do
    old_mode = Application.get_env(:crane, :graph_patch_mode)
    Application.put_env(:crane, :graph_patch_mode, :observe)

    on_exit(fn ->
      withdraw_ours()

      if old_mode,
        do: Application.put_env(:crane, :graph_patch_mode, old_mode),
        else: Application.delete_env(:crane, :graph_patch_mode)
    end)

    :ok
  end

  defp withdraw_ours do
    PipelineServer.list()
    |> Enum.filter(fn
      %Pipeline{kind: :graph_patch, status: :open, subject: s} ->
        String.starts_with?(s["rationale"] || "", @rationale_prefix)

      _ ->
        false
    end)
    |> Enum.each(fn p ->
      PipelineServer.withdraw(
        PipelineServer,
        p.id,
        p.subject["requesting_actor"] || "unknown",
        "test cleanup: agency tally fixture torn down"
      )
    end)
  rescue
    _ -> :ok
  catch
    :exit, _ -> :ok
  end

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp actor!(prefix, attrs) do
    id = uid(prefix)

    {:ok, _} =
      EDS.create_actor(
        id,
        Map.merge(
          %{status: "active", capabilities: [], neighborhood: [], agency_level: 0},
          attrs
        ),
        "Agency tally fixture."
      )

    on_exit(fn ->
      EDS.deregister(id)
      File.rm_rf(Path.join(EDS.actors_root(), id))
    end)

    id
  end

  defp ids(divergences), do: Enum.map(divergences, & &1.id)

  test "divergences/0 names an endorsed actor whose routed level has not caught up" do
    id = actor!("at-apprentice", %{capabilities: [uid("cap")], agency_level: 0})
    refute id in ids(AgencyTally.divergences())
    actor!("at-voter", %{agency_level: 1, agency_votes: %{id => 1}})

    assert EDS.tally_agency(id) == 1

    assert %{id: ^id, agency_level: 0, tally: 1} =
             Enum.find(AgencyTally.divergences(), &(&1.id == id))
  end

  test "NEGATIVE CONTROL: a hand-set agency-1 actor nobody voted for is NOT proposed for demotion" do
    id = actor!("at-veteran", %{capabilities: [uid("cap")], agency_level: 1})

    assert EDS.tally_agency(id) == 0
    refute id in ids(AgencyTally.divergences())
    actor!("at-lowvoter", %{agency_level: 1, agency_votes: %{id => 1}})
    assert EDS.tally_agency(id) == 1
    refute id in ids(AgencyTally.divergences())
  end

  test "NEGATIVE CONTROL: a shadow actor is not granted agency by this path — admission is admit_actor's job" do
    id = actor!("at-ghost", %{status: "shadow", capabilities: [uid("cap")], agency_level: 0})
    actor!("at-ghostvoter", %{agency_level: 1, agency_votes: %{id => 1}})

    assert EDS.tally_agency(id) == 1
    refute id in ids(AgencyTally.divergences())
    twin = actor!("at-twin", %{status: "active", capabilities: [uid("cap")], agency_level: 0})
    actor!("at-twinvoter", %{agency_level: 1, agency_votes: %{twin => 1}})
    assert twin in ids(AgencyTally.divergences())
  end

  test "tick/0 opens a real set_agency graph patch for a real divergence, and does not open a second one next hour" do
    id = actor!("at-tick", %{capabilities: [uid("cap")], agency_level: 0})
    actor!("at-tickvoter", %{agency_level: 1, agency_votes: %{id => 1}})

    assert %{proposed: proposed} = AgencyTally.tick()
    assert proposed >= 1

    pipeline =
      PipelineServer.list()
      |> Enum.find(fn
        %Pipeline{kind: :graph_patch, subject: s} ->
          String.starts_with?(s["rationale"] || "", @rationale_prefix) and
            String.contains?(s["patch_json"] || "", id)

        _ ->
          false
      end)

    assert %Pipeline{status: :open} = pipeline
    assert {:ok, %{"ops" => [op]}} = Jason.decode(pipeline.subject["patch_json"])
    assert op == %{"op" => "set_agency", "id" => id, "level" => 1}
    assert pipeline.subject["requesting_actor"] == "orchestrator:engine"
    assert id in ids(AgencyTally.divergences())
    assert %{proposed: 0, skipped: skipped} = AgencyTally.tick()
    assert skipped >= 1

    matching =
      PipelineServer.list()
      |> Enum.count(fn
        %Pipeline{kind: :graph_patch, subject: s} ->
          String.starts_with?(s["rationale"] || "", @rationale_prefix) and
            String.contains?(s["patch_json"] || "", id)

        _ ->
          false
      end)

    assert matching == 1
  end

  test "tick/0 proposes nothing when no actor's tally exceeds its level" do
    actor!("at-quiet", %{capabilities: [uid("cap")], agency_level: 1})
    assert %{proposed: 0} = AgencyTally.tick()
  end

  test "tick/0 is bounded per sweep so one soul.md edit cannot fill the global pipeline pool" do
    old = Application.get_env(:crane, :agency_tally_max_per_tick)
    Application.put_env(:crane, :agency_tally_max_per_tick, 1)

    on_exit(fn ->
      if old,
        do: Application.put_env(:crane, :agency_tally_max_per_tick, old),
        else: Application.delete_env(:crane, :agency_tally_max_per_tick)
    end)

    a = actor!("at-many-a", %{capabilities: [uid("cap")], agency_level: 0})
    b = actor!("at-many-b", %{capabilities: [uid("cap")], agency_level: 0})
    actor!("at-manyvoter", %{agency_level: 1, agency_votes: %{a => 1, b => 1}})

    assert a in ids(AgencyTally.divergences())
    assert b in ids(AgencyTally.divergences())
    assert %{proposed: 1} = AgencyTally.tick()
  end
end
