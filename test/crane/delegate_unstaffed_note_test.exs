# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.DelegateUnstaffedNoteTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Tools.Delegate

  @route %{via: :not_found, capability: "qqzz-synthesis"}

  defp note(need) do
    {:ok, %{note: note}} = Delegate.annotate_generic_route({:ok, %{result: "x"}}, @route, need)
    note
  end

  test "a PARKED holder is named as the capability's home, not reported as an absence" do
    need = %{
      outcome: :unstaffed,
      capability: "qqzz-synthesis",
      holders: [%{id: "qqzz-unsteered", status: "shadow"}],
      next: "…"
    }

    n = note(need)

    refute n =~ "no actor holds capability"
    assert n =~ "capability 'qqzz-synthesis' IS declared by qqzz-unsteered (shadow)"
    assert n =~ "none is in a routable status"
    assert n =~ "do NOT report the capability as missing or unregistered"
    assert n =~ "GENERIC agent"
  end

  test "two parked holders are both named" do
    need = %{
      outcome: :unstaffed,
      capability: "qqzz-synthesis",
      holders: [%{id: "qqzz-a", status: "shadow"}, %{id: "qqzz-b", status: "offline"}],
      next: "…"
    }

    assert note(need) =~ "IS declared by qqzz-a (shadow), qqzz-b (offline)"
  end

  test "LIVE NEGATIVE: a genuinely undeclared capability still says no actor holds it" do
    for need <- [
          %{outcome: :escalate, to: :sender, next: "…"},
          %{outcome: :spawn_warranted, evidence: %{}, next: "…"},
          nil
        ] do
      n = note(need)
      assert n =~ "no actor holds capability 'qqzz-synthesis'"
      refute n =~ "IS declared by"
    end
  end

  test "the structured need still rides along, so the two can no longer contradict each other" do
    need = %{
      outcome: :unstaffed,
      capability: "qqzz-synthesis",
      holders: [%{id: "qqzz-unsteered", status: "shadow"}],
      disposition: nil,
      next: "next step"
    }

    {:ok, result} = Delegate.annotate_generic_route({:ok, %{result: "x"}}, @route, need)

    assert result.route == :generic
    assert %{outcome: :unstaffed, holders: [%{id: "qqzz-unsteered"}]} = result.unresolved_need
    assert result.note =~ "IS declared by"
  end

  test "a route that DID resolve is not annotated at all" do
    assert Delegate.annotate_generic_route(
             {:ok, %{result: "x"}},
             %{via: :directory, capability: "c"},
             nil
           ) ==
             {:ok, %{result: "x"}}
  end
end
