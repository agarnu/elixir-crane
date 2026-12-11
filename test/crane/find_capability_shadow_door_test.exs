# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.FindCapabilityShadowDoorTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.PipelineServer
  alias Crane.Tools.FindCapability

  setup do
    me = self()
    old_mode = Application.fetch_env(:crane, :admission_mode)
    old_emitter = Application.fetch_env(:crane, :admission_emitter)

    Application.put_env(:crane, :admission_emitter, fn stream, type, payload ->
      send(me, {:admission_event, stream, type, payload})
      :ok
    end)

    Application.put_env(:crane, :admission_mode, :petition)

    on_exit(fn ->
      for {k, old} <- [{:admission_mode, old_mode}, {:admission_emitter, old_emitter}] do
        case old do
          {:ok, v} -> Application.put_env(:crane, k, v)
          :error -> Application.delete_env(:crane, k)
        end
      end
    end)

    :ok
  end

  defp register!(id, attrs) do
    :ok = EDS.register(id, Map.merge(%{name: id}, attrs))
    on_exit(fn -> EDS.deregister(id) end)
    id
  end

  defp open_graph_patches do
    PipelineServer.list() |> Enum.count(&(&1.kind == :graph_patch and &1.status == :open))
  end

  test "a shadow hit names the door, records the reach as a LOOKUP, and never proposes — even under :petition" do
    cap = "qqzz-door-#{System.unique_integer([:positive])}"

    parked =
      register!("fc-door-#{System.unique_integer([:positive])}", %{
        status: "shadow",
        capabilities: [cap],
        agency_level: 1
      })

    before = open_graph_patches()

    {:ok, result} = FindCapability.execute(%{"__job_id__" => "t-door", "capability" => parked})

    assert result.routable == false
    assert result.status == "shadow"
    assert result.routing_note =~ "UNSTAFFED"
    assert result.routing_note =~ "will be refused"
    assert result.routing_note =~ "admit_actor"
    assert result.routing_note =~ parked
    assert result.routing_note =~ "For this job:"
    refute result.routing_note =~ "report_gap"

    assert_receive {:admission_event, "governance", "shadow_actor_reached",
                    %{
                      actor_id: ^parked,
                      seam: :find_capability,
                      lookup_only: true,
                      disposition: :told
                    }},
                   500

    assert open_graph_patches() == before, "a lookup opened an admission pipeline"
  end

  test "CONTROL: an offline (not shadow) actor keeps the old note and records nothing — admission is not its remedy" do
    cap = "qqzz-door-off-#{System.unique_integer([:positive])}"

    offline =
      register!("fc-door-off-#{System.unique_integer([:positive])}", %{
        status: "offline",
        capabilities: [cap]
      })

    {:ok, result} = FindCapability.execute(%{"__job_id__" => "t-door", "capability" => offline})

    assert result.routable == false
    assert result.status == "offline"
    assert result.routing_note =~ "report_gap"
    refute result.routing_note =~ "admit_actor"
    refute_receive {:admission_event, _, "shadow_actor_reached", _}, 100
  end

  test "CONTROL: an acting actor is routable, says so in words, and names no admission door" do
    cap = "qqzz-door-live-#{System.unique_integer([:positive])}"

    live =
      register!("fc-door-live-#{System.unique_integer([:positive])}", %{
        status: "active",
        capabilities: [cap],
        agency_level: 1
      })

    {:ok, result} = FindCapability.execute(%{"__job_id__" => "t-door", "capability" => live})
    assert result.routable == true
    assert result.status == "active"
    assert result.routing_note =~ "ACTIVE and ROUTABLE"
    refute result.routing_note =~ "admit_actor"
    refute result.routing_note =~ "UNSTAFFED"
  end
end
