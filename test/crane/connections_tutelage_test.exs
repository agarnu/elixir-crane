# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ConnectionsTutelageTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ExpertiseDirectoryServer, as: EDS

  setup do
    on_exit(fn ->
      :crane_actor_directory
      |> :ets.tab2list()
      |> Enum.filter(fn {id, _} -> is_binary(id) and String.starts_with?(id, "tut-test-") end)
      |> Enum.each(fn {id, _} -> :ets.delete(:crane_actor_directory, id) end)

      root = EDS.actors_root()

      case File.ls(root) do
        {:ok, entries} ->
          entries
          |> Enum.filter(&String.starts_with?(&1, "tut-test-"))
          |> Enum.each(&File.rm_rf(Path.join(root, &1)))

        _ ->
          :ok
      end
    end)

    :ok
  end

  defp uid(prefix), do: "tut-test-#{prefix}#{System.unique_integer([:positive])}"
  defp ucap(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp agent(attrs \\ %{}) do
    id = uid("agent")

    :ok =
      EDS.register(
        id,
        Map.merge(%{type: "agent", capabilities: [], neighborhood: [], agency_level: 2}, attrs)
      )

    id
  end

  defp tool(attrs \\ %{}) do
    id = uid("tool")

    :ok =
      EDS.register(
        id,
        Map.merge(
          %{
            type: "tool",
            capabilities: [],
            neighborhood: [],
            agency_level: 0,
            module: Crane.Tools.Echo
          },
          attrs
        )
      )

    id
  end

  defp sync, do: :sys.get_state(EDS)

  defp bond(a, b) do
    for _ <- 1..4, do: EDS.record_interaction(a, b)
    sync()
    :ok
  end

  defp tutored_tool(caps \\ []) do
    t = agent()
    w = tool(%{capabilities: caps})
    :ok = EDS.assign_tutor(w, t, t)
    {t, w}
  end

  describe "the gap tutelage closes" do
    test "without a tutor, a proposal to a tool actor can never be accepted" do
      cap = ucap("parsing")
      a = agent()
      w = tool(%{capabilities: [cap]})
      :ok = bond(a, w)
      assert :ok = EDS.propose_connection(a, w, "delegate", cap, %{source: "test"})
      assert {:error, :not_the_target} = EDS.accept_connection(a, w, "delegate", cap, a)
      refute EDS.connected?(a, w, "delegate", cap)
      assert Enum.any?(EDS.list_connection_proposals(), &(elem(&1, 0) == {a, w, "delegate", cap}))
    end

    test "with a tutor, the same proposal completes" do
      cap = ucap("parsing")
      a = agent()
      {t, w} = tutored_tool([cap])

      assert :ok = EDS.propose_connection(a, w, "delegate", cap, %{source: "test"})
      assert :ok = EDS.accept_connection(a, w, "delegate", cap, t)
      assert EDS.connected?(a, w, "delegate", cap)
    end
  end

  describe "the tutor is a proxy, never a party" do
    test "the arc names the ward on both the storage and recovery side" do
      cap = ucap("parsing")
      a = agent()
      {t, w} = tutored_tool([cap])

      assert :ok = EDS.propose_connection(a, w, "delegate", cap)
      assert :ok = EDS.accept_connection(a, w, "delegate", cap, t)
      assert EDS.connections(a) == %{w => [{"delegate", cap}]}
      assert EDS.connections_to(w) == %{a => [{"delegate", cap}]}
      assert EDS.connections(t) == %{}
      assert EDS.connections_to(t) == %{}
      refute EDS.connected?(a, t, "delegate", cap)
    end

    test "a ward as SOURCE also stores the arc on the ward, not the tutor" do
      cap = ucap("style-guide")
      b = agent(%{capabilities: [cap]})
      {t, w} = tutored_tool()

      assert :ok = EDS.propose_connection(w, b, "consult", cap, %{by: t})
      assert :ok = EDS.accept_connection(w, b, "consult", cap, b)

      assert EDS.connections(w) == %{b => [{"consult", cap}]}
      assert EDS.connections(t) == %{}
    end

    test "a tutor cannot accept for an actor that is not its ward" do
      {t, _own_ward} = tutored_tool()

      cap = ucap("rag")
      a = agent()
      b = agent(%{capabilities: [cap]})
      :ok = bond(a, b)
      assert :ok = EDS.propose_connection(a, b, "delegate", cap)

      assert {:error, :not_the_target} = EDS.accept_connection(a, b, "delegate", cap, t)
      refute EDS.connected?(a, b, "delegate", cap)
    end
  end

  describe "who may be a ward" do
    test "an agentic actor is refused — it negotiates for itself" do
      t = agent()
      peer = agent()

      assert {:error, :not_a_ward} = EDS.assign_tutor(peer, t, t)
      assert EDS.tutor(peer) == nil
    end

    test "a tutor: field written behind the API's back is INERT on an agentic soul" do
      cap = ucap("rag")
      t = agent()
      peer = agent(%{capabilities: [cap]})
      :ok = EDS.governance_update(peer, %{tutor: t})
      assert EDS.get_soul(peer) |> Map.get(:tutor) == t
      assert EDS.tutor(peer) == nil

      a = agent()
      :ok = bond(a, peer)
      assert :ok = EDS.propose_connection(a, peer, "delegate", cap)
      assert {:error, :not_the_target} = EDS.accept_connection(a, peer, "delegate", cap, t)
    end

    test "a non-agentic tutor is refused" do
      w = tool()
      not_agentic = tool()

      assert {:error, :not_agentic_tutor} = EDS.assign_tutor(w, not_agentic, not_agentic)
    end

    test "self-tutelage is refused" do
      w = tool()
      assert {:error, :self_tutelage} = EDS.assign_tutor(w, w, w)
    end

    test "unknown actors are refused on either side" do
      t = agent()
      w = tool()

      assert {:error, {:unknown_actor, "nope-ward"}} = EDS.assign_tutor("nope-ward", t, t)

      assert {:error, {:unknown_actor, "nope-tutor"}} =
               EDS.assign_tutor(w, "nope-tutor", "nope-tutor")
    end
  end

  describe "exclusivity and transfer (the git-ownership model)" do
    test "an unclaimed ward is claimed by the prospective tutor itself" do
      t = agent()
      w = tool()
      third = agent()
      assert {:error, :not_the_tutor} = EDS.assign_tutor(w, t, third)
      assert EDS.tutor(w) == nil

      assert :ok = EDS.assign_tutor(w, t, t)
      assert EDS.tutor(w) == t
      assert EDS.wards(t) == [w]
    end

    test "a claimed ward can only be handed over by the incumbent" do
      {t, w} = tutored_tool()
      challenger = agent()

      assert {:error, :already_tutored} = EDS.assign_tutor(w, challenger, challenger)
      assert EDS.tutor(w) == t

      assert :ok = EDS.assign_tutor(w, challenger, t)
      assert EDS.tutor(w) == challenger
      assert EDS.wards(t) == []
      assert EDS.wards(challenger) == [w]
    end

    test "re-assigning the incumbent is idempotent" do
      {t, w} = tutored_tool()
      assert :ok = EDS.assign_tutor(w, t, t)
      assert EDS.tutor(w) == t
    end

    test "only the incumbent may release" do
      {t, w} = tutored_tool()
      other = agent()

      assert {:error, :not_the_tutor} = EDS.release_tutor(w, other)
      assert :ok = EDS.release_tutor(w, t)
      assert EDS.tutor(w) == nil
      assert {:error, :not_tutored} = EDS.release_tutor(w, t)
    end
  end

  describe "connections survive tutelage changes" do
    test "a handover leaves the ward's arcs exactly where they were" do
      cap = ucap("parsing")
      a = agent()
      {t, w} = tutored_tool([cap])
      successor = agent()

      assert :ok = EDS.propose_connection(a, w, "delegate", cap)
      assert :ok = EDS.accept_connection(a, w, "delegate", cap, t)

      assert :ok = EDS.assign_tutor(w, successor, t)

      assert EDS.connected?(a, w, "delegate", cap)
      assert :ok = EDS.revoke_connection(a, w, "delegate", cap, successor)
      refute EDS.connected?(a, w, "delegate", cap)
    end

    test "a release orphans the ward without severing its arcs; the counterparty can still revoke" do
      cap = ucap("style-guide")
      a = agent()
      {t, w} = tutored_tool([cap])

      assert :ok = EDS.propose_connection(a, w, "consult", cap)
      assert :ok = EDS.accept_connection(a, w, "consult", cap, t)

      assert :ok = EDS.release_tutor(w, t)
      assert EDS.tutor(w) == nil
      assert EDS.connected?(a, w, "consult", cap)
      assert {:error, :not_an_endpoint} = EDS.revoke_connection(a, w, "consult", cap, t)
      assert :ok = EDS.revoke_connection(a, w, "consult", cap, a)
      refute EDS.connected?(a, w, "consult", cap)
    end
  end

  describe "the neighborhood promotion gate" do
    test "is waived when an endpoint is a ward" do
      cap = ucap("parsing")
      a = agent()
      {_t, w} = tutored_tool([cap])

      refute w in (EDS.get_soul(a) |> Map.get(:neighborhood, []))
      assert :ok = EDS.propose_connection(a, w, "delegate", cap)
    end

    test "is NOT waived for an untutored level-0 actor" do
      cap = ucap("parsing")
      a = agent()
      w = tool(%{capabilities: [cap]})

      assert {:error, :not_neighbors} = EDS.propose_connection(a, w, "delegate", cap)
    end

    test "is NOT waived between two ordinary agentic actors" do
      cap = ucap("rag")
      a = agent()
      b = agent(%{capabilities: [cap]})

      assert {:error, :not_neighbors} = EDS.propose_connection(a, b, "delegate", cap)
    end
  end

  describe "tutelage and retirement" do
    test "an ossified tutor stops speaking for its wards, orphaning them" do
      {t, w} = tutored_tool()
      assert EDS.tutor(w) == t

      :ok = EDS.governance_update(t, %{status: "ossified"})
      assert EDS.get_soul(w) |> Map.get(:tutor) == t
      assert EDS.tutor(w) == nil
      fresh = agent()
      assert :ok = EDS.assign_tutor(w, fresh, fresh)
      assert EDS.tutor(w) == fresh
    end

    test "an ossified ward is refused a tutor — it needs no representative" do
      t = agent()
      w = tool()
      :ok = EDS.governance_update(w, %{status: "ossified"})

      assert {:error, :ossified_ward} = EDS.assign_tutor(w, t, t)
    end

    test "an ossified actor cannot become a tutor" do
      w = tool()
      t = agent()
      :ok = EDS.governance_update(t, %{status: "ossified"})

      assert {:error, :ossified_tutor} = EDS.assign_tutor(w, t, t)
    end
  end

  describe "persistence" do
    test "tutor survives the soul.md round trip and an organic bond rewrite" do
      {t, w} = tutored_tool()
      other = agent()
      :ok = bond(w, other)
      assert other in (EDS.get_soul(w) |> Map.get(:neighborhood, []))

      assert EDS.get_soul(w) |> Map.get(:tutor) == t
      assert EDS.tutor(w) == t
    end
  end
end
