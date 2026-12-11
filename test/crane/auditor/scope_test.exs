# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.ScopeTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Auditor.Scope
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Planes

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp register!(id, attrs \\ %{}) do
    :ok =
      EDS.register(
        id,
        Map.merge(
          %{type: "worker", capabilities: ["scope-test"], agency_level: 1, status: "active"},
          attrs
        )
      )

    id
  end

  test "the threshold is max(7, ceil(n/3)) — 7 is an absolute floor" do
    assert Scope.required_signatories(0) == 7
    assert Scope.required_signatories(5) == 7
    assert Scope.required_signatories(21) == 7
    assert Scope.required_signatories(22) == 8
    assert Scope.required_signatories(30) == 10
    assert Scope.required_signatories(100) == 34
  end

  test "parse and describe round-trip the three levels" do
    assert {:ok, :global} = Scope.parse("global")
    assert {:ok, {:plane, "p1"}} = Scope.parse("plane:p1")
    assert {:ok, {:graph, "anchor"}} = Scope.parse("graph:anchor")
    assert {:ok, {:plane, "p1"}} = Scope.parse(%{"kind" => "plane", "id" => "p1"})
    assert {:error, :bad_scope} = Scope.parse("planet:x")
    assert {:error, :bad_scope} = Scope.parse("plane:")
    assert Scope.describe({:graph, "a"}) == "graph:a"
    assert Scope.level({:plane, "x"}) == :plane
  end

  test "a voter is registered, acting and agentic — tools, shadow and ossified actors cannot sign" do
    voter = register!(uid("scope-voter"))
    tool = register!(uid("scope-tool"), %{agency_level: 0})
    shadow = register!(uid("scope-shadow"), %{status: "shadow"})
    ossified = register!(uid("scope-oss"), %{status: "ossified"})
    on_exit(fn -> Enum.each([voter, tool, shadow, ossified], &EDS.deregister/1) end)

    assert Scope.voter?(voter)
    refute Scope.voter?(tool)
    refute Scope.voter?(shadow)
    refute Scope.voter?(ossified)
    refute Scope.voter?("never-registered-#{System.unique_integer()}")

    members = Scope.members(:global)
    assert voter in members
    refute tool in members
    refute shadow in members
  end

  test "plane scope is the plane's actor bindings, filtered to voters" do
    plane_id = uid("scope-plane")
    {:ok, _} = Planes.create(%{id: plane_id, name: "scope test plane"})

    voters = for i <- 1..3, do: register!(uid("scope-pv#{i}"))
    tool = register!(uid("scope-ptool"), %{agency_level: 0})
    on_exit(fn -> Enum.each(voters ++ [tool], &EDS.deregister/1) end)

    Enum.each(voters ++ [tool], fn a ->
      :ok = Planes.add_binding(plane_id, %{"type" => "actor", "ref" => a})
    end)

    assert Scope.members({:plane, plane_id}) == Enum.sort(voters)
    assert Scope.members({:plane, "no-such-plane-#{System.unique_integer()}"}) == []
    refute Scope.callable?({:plane, plane_id})
  end

  test "graph scope is the connected neighborhood component of the anchor, filtered to voters" do
    a = uid("scope-ga")
    b = uid("scope-gb")
    c = uid("scope-gc")
    d = uid("scope-gd")
    lone = uid("scope-glone")

    register!(a, %{neighborhood: [b]})
    register!(b, %{neighborhood: [c]})
    register!(c)
    register!(d, %{status: "shadow", neighborhood: [a]})
    register!(lone)
    on_exit(fn -> Enum.each([a, b, c, d, lone], &EDS.deregister/1) end)

    members = Scope.members({:graph, a})
    assert Enum.sort(members) == Enum.sort([a, b, c])
    refute d in members
    refute lone in members
    assert d in Scope.raw_members({:graph, a})
    assert Scope.members({:graph, lone}) == [lone]
  end
end
