# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Governance.ElectorateTest do
  @moduledoc false
  use ExUnit.Case, async: true

  alias Crane.Governance.Electorate
  alias Crane.Governance.Pipeline

  @doc false
  def fixed_plane(_descriptor), do: {:ok, ["alice", "bob"]}

  defp roster_pipeline(roster, descriptor_extra \\ %{}) do
    {:ok, p, _} =
      Pipeline.propose(:test, "secede", "alice",
        threshold: {:quorum, %{rule: :simple_majority, required: 2}},
        scope: %{
          descriptor: Map.merge(descriptor_extra, %{"roster" => roster}),
          member?: fn a -> a in roster end
        }
      )

    p
  end

  describe "applicability" do
    test "a scope with no roster has nothing to drift from" do
      {:ok, unscoped, _} =
        Pipeline.propose(:test, "s", "me",
          threshold: {:quorum, %{rule: :simple_majority, required: 1}}
        )

      assert Electorate.check(unscoped) == :not_applicable

      {:ok, arbiter, _} =
        Pipeline.propose(:test, "s", "me",
          threshold: {:quorum, %{rule: :simple_majority, required: 1}},
          scope: %{descriptor: %{"arbiter" => "engineer"}, member?: fn a -> a == "engineer" end}
        )

      assert Electorate.check(arbiter) == :not_applicable
    end

    test "a roster with no plane and no named resolver cannot be checked" do
      p = roster_pipeline(["alice", "bob"])
      assert Electorate.check(p) == {:unresolvable, :no_resolver}
    end

    test "a bare descriptor is checked, not mistaken for a scope without one" do
      descriptor = %{"plane" => "plane-1", "roster" => ["alice"]}
      assert {:drift, _} = Electorate.check(descriptor, live_members: ["alice", "bob"])
    end
  end

  describe "drift detection" do
    test "a roster matching live membership is in sync" do
      p = roster_pipeline(["alice", "bob"], %{"plane" => "plane-1"})
      assert Electorate.check(p, live_members: ["bob", "alice"]) == :in_sync
    end

    test "an actor joining the plane mid-vote surfaces as drift" do
      p = roster_pipeline(["alice", "bob"], %{"plane" => "plane-1"})

      assert {:drift, drift} = Electorate.check(p, live_members: ["alice", "bob", "carol"])
      assert drift.joined == ["carol"]
      assert drift.departed == []
    end

    test "an actor leaving the plane mid-vote surfaces as drift" do
      p = roster_pipeline(["alice", "bob", "carol"], %{"plane" => "plane-1"})

      assert {:drift, drift} = Electorate.check(p, live_members: ["alice", "bob"])
      assert drift.joined == []
      assert drift.departed == ["carol"]
    end

    test "roster order and duplicates do not count as drift" do
      p = roster_pipeline(["bob", "alice", "alice"], %{"plane" => "plane-1"})
      assert Electorate.check(p, live_members: ["alice", "bob"]) == :in_sync
    end

    test "an empty live plane against a non-empty roster is drift, not in sync" do
      p = roster_pipeline(["alice", "bob"], %{"plane" => "plane-1"})

      assert {:drift, drift} = Electorate.check(p, live_members: [])
      assert Enum.sort(drift.departed) == ["alice", "bob"]
    end

    test "the drift signature is stable but changes as drift grows" do
      p = roster_pipeline(["alice", "bob"], %{"plane" => "plane-1"})

      {:drift, one} = Electorate.check(p, live_members: ["alice", "bob", "carol"])
      {:drift, same} = Electorate.check(p, live_members: ["bob", "carol", "alice"])
      {:drift, more} = Electorate.check(p, live_members: ["alice", "bob", "carol", "dave"])

      assert Electorate.signature(one) == Electorate.signature(same)
      assert Electorate.signature(one) != Electorate.signature(more)
    end
  end

  describe "named resolvers" do
    test "a `plane` key implies the plane_members resolver" do
      assert Electorate.resolver_name(%{"plane" => "plane-1"}) == "plane_members"
      assert Electorate.resolver_name(%{"resolver" => "custom", "plane" => "p"}) == "custom"
      assert Electorate.resolver_name(%{"roster" => []}) == nil
    end

    test "a registered resolver is invoked with the descriptor" do
      test = self()

      resolvers = %{
        "plane_members" => fn descriptor ->
          send(test, {:resolved, descriptor["plane"]})
          {:ok, ["alice", "bob", "carol"]}
        end
      }

      p = roster_pipeline(["alice", "bob"], %{"plane" => "plane-1"})

      assert {:drift, drift} = Electorate.check(p, resolvers: resolvers)
      assert_receive {:resolved, "plane-1"}
      assert drift.joined == ["carol"]
      assert drift.resolver == "plane_members"
    end

    test "a resolver must return {:ok, list} — a bare list is not the contract" do
      resolvers = %{"plane_members" => fn _ -> ["alice", "bob"] end}
      p = roster_pipeline(["alice", "bob"], %{"plane" => "plane-1"})

      assert {:unresolvable, {:bad_resolver_result, _}} =
               Electorate.check(p, resolvers: resolvers)
    end

    test "a {mod, fun} resolver is invoked with the descriptor" do
      resolvers = %{"plane_members" => {__MODULE__, :fixed_plane}}
      p = roster_pipeline(["alice"], %{"plane" => "plane-1"})

      assert {:drift, drift} = Electorate.check(p, resolvers: resolvers)
      assert drift.joined == ["bob"]
    end

    test "a registry entry that is not callable degrades to unresolvable" do
      p = roster_pipeline(["alice"], %{"plane" => "plane-1"})

      assert {:unresolvable, {:resolver_raised, _}} =
               Electorate.check(p, resolvers: %{"plane_members" => "not a function"})
    end

    test "an explicitly named but unregistered resolver is a loud misconfiguration" do
      p = roster_pipeline(["alice"], %{"resolver" => "plane_members", "plane" => "p"})

      assert Electorate.check(p, resolvers: %{}) == {:unresolvable, :no_resolver}
      assert Electorate.misconfigured?(p.scope.descriptor, :no_resolver)
    end

    test "an implied-but-absent resolver is the expected quiet case" do
      refute Electorate.misconfigured?(%{"plane" => "p", "roster" => []}, :no_resolver)
    end
  end

  describe "fail-soft" do
    test "a raising resolver degrades to unresolvable, it does not propagate" do
      resolvers = %{"plane_members" => fn _ -> raise "plane registry down" end}
      p = roster_pipeline(["alice"], %{"plane" => "plane-1"})

      assert {:unresolvable, {:resolver_raised, message}} =
               Electorate.check(p, resolvers: resolvers)

      assert message =~ "plane registry down"
    end

    test "a throwing resolver degrades to unresolvable" do
      resolvers = %{"plane_members" => fn _ -> throw(:nope) end}
      p = roster_pipeline(["alice"], %{"plane" => "plane-1"})

      assert {:unresolvable, {:resolver_raised, _}} = Electorate.check(p, resolvers: resolvers)
    end

    test "a resolver returning junk degrades to unresolvable, never to open membership" do
      resolvers = %{"plane_members" => fn _ -> %{not: "a list"} end}
      p = roster_pipeline(["alice"], %{"plane" => "plane-1"})

      assert {:unresolvable, {:bad_resolver_result, _}} =
               Electorate.check(p, resolvers: resolvers)
    end

    test "a resolver returning an error tuple degrades to unresolvable" do
      resolvers = %{"plane_members" => fn _ -> {:error, :plane_not_found} end}
      p = roster_pipeline(["alice"], %{"plane" => "plane-1"})

      assert Electorate.check(p, resolvers: resolvers) ==
               {:unresolvable, {:resolver_error, :plane_not_found}}
    end

    test "an unresolvable check never widens the electorate" do
      p = roster_pipeline(["alice"], %{"plane" => "plane-1"})

      assert {:unresolvable, _} =
               Electorate.check(p, resolvers: %{"plane_members" => fn _ -> nil end})

      assert {:error, :not_in_scope} = Pipeline.position(p, "outsider", :assent)
    end
  end

  describe "event payload" do
    test "is JSON-safe and does not duplicate the roster" do
      p = roster_pipeline(["alice", "bob"], %{"plane" => "plane-1"})
      {:drift, drift} = Electorate.check(p, live_members: ["alice", "bob", "carol"])

      payload = Electorate.event_payload(p.id, drift, status: "open")

      assert payload["id"] == p.id
      assert payload["plane"] == "plane-1"
      assert payload["joined"] == ["carol"]
      assert payload["frozen_size"] == 2
      assert payload["live_size"] == 3
      assert payload["status"] == "open"
      refute Map.has_key?(payload, "frozen")
      assert {:ok, _} = Jason.encode(payload)
    end
  end
end
