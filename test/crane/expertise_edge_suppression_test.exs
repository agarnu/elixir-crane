# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ExpertiseEdgeSuppressionTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS
  @a "supp-test-a#{System.unique_integer([:positive])}"
  @b "supp-test-b#{System.unique_integer([:positive])}"

  defp register(id, attrs \\ %{}) do
    :ok = EDS.register(id, Map.merge(%{type: "agent", capabilities: [], neighborhood: []}, attrs))
  end

  defp sync, do: :sys.get_state(EDS)

  defp interact(a, b, times) do
    for _ <- 1..times, do: EDS.record_interaction(a, b)
    sync()
  end

  defp neighbors(id), do: EDS.get_soul(id) |> Map.get(:neighborhood, [])

  test "suppressed pair does not bond at threshold; bonds after explicit lift" do
    register(@a)
    register(@b)

    assert :ok = EDS.suppress_edge(@a, @b, %{source: "test", reason: "governance decision"})
    assert EDS.edge_suppressed?(@b, @a)

    assert Enum.any?(EDS.list_suppressed_edges(), fn {key, _meta} ->
             key == if(@a < @b, do: {@a, @b}, else: {@b, @a})
           end)

    interact(@a, @b, 3)
    refute @b in neighbors(@a)
    refute @a in neighbors(@b)
    assert :ok = EDS.lift_edge_suppression(@a, @b, %{source: "test"})
    refute EDS.edge_suppressed?(@a, @b)

    interact(@a, @b, 1)
    assert @b in neighbors(@a)
    assert @a in neighbors(@b)
  end

  test "ossified endpoint is never organically bonded" do
    fossil = "supp-test-fossil#{System.unique_integer([:positive])}"
    live = "supp-test-live#{System.unique_integer([:positive])}"

    register(fossil, %{status: "ossified", prior_status: "active"})
    register(live)

    interact(fossil, live, 4)
    refute live in neighbors(fossil)
    refute fossil in neighbors(live)
  end

  test "lift of a non-suppressed pair is a no-op" do
    register(@a)
    register(@b)
    assert :ok = EDS.lift_edge_suppression("supp-test-nope-x", "supp-test-nope-y")
  end

  test "suppression_state_from_events folds newest-first history into current state" do
    events = [
      %{
        type: "edge_suppression_set",
        payload: %{"actor_a" => "p", "actor_b" => "q", "reason" => "re-severed"}
      },
      %{type: "edge_suppression_lifted", payload: %{"actor_a" => "p", "actor_b" => "q"}},
      %{
        type: "edge_suppression_set",
        payload: %{"actor_a" => "p", "actor_b" => "q", "reason" => "first"}
      },
      %{type: "edge_suppression_set", payload: %{"actor_a" => "y", "actor_b" => "x"}},
      %{type: "bond_suppressed", payload: %{"actor_a" => "m", "actor_b" => "n"}},
      %{type: "edge_suppression_set", payload: %{"malformed" => true}}
    ]

    state = EDS.suppression_state_from_events(events)
    assert %{"reason" => "re-severed"} = state[{"p", "q"}]
    assert Map.has_key?(state, {"x", "y"})
    assert map_size(state) == 2
  end
end
