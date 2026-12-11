# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.ConnectionsToolTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.ContextBuffer
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Permissions
  alias Crane.Permissions.Reach
  alias Crane.Tool.Manifest
  alias Crane.Tools.ConnectionsTool

  defp uid(prefix), do: "conn-tool-#{prefix}#{System.unique_integer([:positive])}"
  defp ucap(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp register(id, attrs \\ %{}) do
    :ok =
      EDS.register(
        id,
        Map.merge(%{type: "agent", agency_level: 1, capabilities: [], neighborhood: []}, attrs)
      )

    on_exit(fn -> EDS.deregister(id) end)
    id
  end

  defp sync, do: :sys.get_state(EDS)

  defp bond(a, b) do
    for _ <- 1..4, do: EDS.record_interaction(a, b)
    sync()
    :ok
  end

  defp neighbor_pair(caps) do
    a = register(uid("a"), %{capabilities: caps})
    b = register(uid("b"), %{capabilities: caps})
    :ok = bond(a, b)
    {a, b}
  end

  defp job_for(actor) do
    job_id = uid("job")
    ContextBuffer.register_job(job_id, %{actor_id: actor, goal: "connections tool test"})
    job_id
  end

  defp as(actor, params) do
    ConnectionsTool.execute(Map.put(params, "__job_id__", job_for(actor)))
  end

  test "the tool resolves via the builtin actor id" do
    assert ConnectionsTool = EDS.resolve_tool_module("connections")
    assert "connections" in EDS.list_tools()
  end

  describe "identity is fail-closed" do
    test "no __job_id__ is unattributable" do
      assert {:error, :unattributable, msg} = ConnectionsTool.execute(%{"action" => "list"})
      assert msg =~ "__job_id__"
    end

    test "a job with no registered meta is unattributable" do
      assert {:error, :unattributable, _} =
               ConnectionsTool.execute(%{"action" => "list", "__job_id__" => uid("ghost")})
    end
  end

  describe "the full handshake through the tool" do
    test "propose → list (both sides) → accept establishes a routing arc" do
      cap = ucap("tool-rag")
      {a, b} = neighbor_pair([cap])

      assert {:ok, %{proposed: true, from: ^a, to: ^b}} =
               as(a, %{
                 "action" => "propose",
                 "to" => b,
                 "function" => "delegate",
                 "scope" => cap,
                 "note" => "we keep doing this"
               })

      assert {:ok, a_view} = as(a, %{"action" => "list"})
      assert Enum.any?(a_view.my_pending_proposals, &(&1.to == b and &1.scope == cap))
      assert a_view.outgoing == []

      assert {:ok, b_view} = as(b, %{})

      assert [%{from: ^a, function: "delegate", scope: ^cap, note: "we keep doing this"}] =
               Enum.filter(b_view.proposals_awaiting_my_answer, &(&1.from == a))

      assert {:ok, %{accepted: true}} =
               as(b, %{
                 "action" => "accept",
                 "from" => a,
                 "function" => "delegate",
                 "scope" => cap
               })

      assert {:ok, a_after} = as(a, %{"action" => "list"})
      assert [%{peer: ^b, function: "delegate", scope: ^cap}] = a_after.outgoing
      assert a_after.my_pending_proposals == []
      assert {:connection, ^b} = EDS.route(cap, from: a)
    end

    test "decline consumes the proposal; withdraw takes one back" do
      cap = ucap("tool-fact")
      {a, b} = neighbor_pair([cap])

      assert {:ok, %{proposed: true}} =
               as(a, %{"action" => "propose", "to" => b, "function" => "consult", "scope" => cap})

      assert {:ok, %{declined: true}} =
               as(b, %{
                 "action" => "decline",
                 "from" => a,
                 "function" => "consult",
                 "scope" => cap
               })

      refute EDS.connected?(a, b, "consult", cap)

      assert {:ok, %{proposed: true}} =
               as(a, %{"action" => "propose", "to" => b, "function" => "consult", "scope" => cap})

      assert {:ok, %{withdrawn: true}} =
               as(a, %{"action" => "withdraw", "to" => b, "function" => "consult", "scope" => cap})

      assert {:ok, b_view} = as(b, %{"action" => "list"})
      refute Enum.any?(b_view.proposals_awaiting_my_answer, &(&1.from == a))
    end
  end

  describe "server refusals are relayed with an explanation" do
    test "not_neighbors names the missing precondition" do
      cap = ucap("cold")
      a = register(uid("cold-a"), %{capabilities: [cap]})
      b = register(uid("cold-b"), %{capabilities: [cap]})

      assert {:error, :execution, msg} =
               as(a, %{"action" => "propose", "to" => b, "function" => "delegate", "scope" => cap})

      assert msg =~ "not neighbors"
      assert msg =~ "3+"
    end

    test "scope_not_capability points at find_capability" do
      {a, b} = neighbor_pair([ucap("real")])

      assert {:error, :execution, msg} =
               as(a, %{
                 "action" => "propose",
                 "to" => b,
                 "function" => "delegate",
                 "scope" => ucap("imaginary")
               })

      assert msg =~ "capabilities"
      assert msg =~ "find_capability"
    end

    test "answering a proposal that does not exist explains itself" do
      cap = ucap("ghost")
      {a, b} = neighbor_pair([cap])

      assert {:error, :execution, msg} =
               as(b, %{
                 "action" => "accept",
                 "from" => a,
                 "function" => "delegate",
                 "scope" => cap
               })

      assert msg =~ "no pending proposal"
    end

    test "already_connected and already_proposed name what there is nothing left to do about" do
      cap = ucap("dup")
      {a, b} = neighbor_pair([cap])

      assert {:ok, %{proposed: true}} =
               as(a, %{"action" => "propose", "to" => b, "function" => "consult", "scope" => cap})

      assert {:error, :execution, msg} =
               as(a, %{"action" => "propose", "to" => b, "function" => "consult", "scope" => cap})

      assert msg =~ "already pending"

      assert {:ok, %{accepted: true}} =
               as(b, %{"action" => "accept", "from" => a, "function" => "consult", "scope" => cap})

      assert {:error, :execution, msg2} =
               as(a, %{"action" => "propose", "to" => b, "function" => "consult", "scope" => cap})

      assert msg2 =~ "already established"
    end
  end

  describe "schema guards" do
    test "propose without target/function/scope is a schema error, not a crash" do
      a = register(uid("schema"))
      assert {:error, :schema, msg} = as(a, %{"action" => "propose"})
      assert msg =~ "'to'"
    end

    test "self-connection is refused before reaching the server" do
      a = register(uid("selfie"))

      assert {:error, :schema, msg} =
               as(a, %{
                 "action" => "propose",
                 "to" => a,
                 "function" => "consult",
                 "scope" => ucap("s")
               })

      assert msg =~ "yourself"
    end

    test "an unknown action lists the vocabulary" do
      a = register(uid("verb"))
      assert {:error, :schema, msg} = as(a, %{"action" => "promote"})
      assert msg =~ "list, propose, accept, decline, withdraw"
    end
  end

  describe "manifest and channel posture" do
    test "declares [:soul_mutation, :registry_read], which is :locked" do
      manifest = ConnectionsTool.manifest()
      assert %Manifest{} = manifest
      assert Enum.sort(manifest.reach) == Enum.sort([:soul_mutation, :registry_read])
      assert Reach.tier(manifest.reach) == :locked
      assert Permissions.tier("connections") == :locked
    end

    test "locked on every gated channel by tier alone — no ChannelPolicy entry needed" do
      assert Crane.Tools.ConnectionsTool = EDS.resolve_tool_module("connections")
      refute Permissions.channel_denied?(nil, "connections")

      for channel <- Permissions.gated_channels() do
        assert Permissions.channel_denied?(channel, "connections"),
               "connections leaked onto #{channel}"

        assert {:deny, {:tier, :locked}} =
                 Permissions.static_decision(
                   Crane.Permissions.ChannelPolicy.profile(channel),
                   "connections"
                 )
      end
    end
  end
end
