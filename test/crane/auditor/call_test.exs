# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Auditor.CallTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Auditor.Call
  alias Crane.ExpertiseDirectoryServer, as: EDS
  alias Crane.Governance.{Pipeline, PipelineServer}
  alias Crane.Planes

  defp uid(prefix), do: "#{prefix}-#{System.unique_integer([:positive])}"

  defp start_server do
    start_supervised!({PipelineServer, [name: nil, emitter: fn _s, _t, _p -> :ok end]})
  end

  defp register_voters(n, prefix) do
    ids = for i <- 1..n, do: uid("#{prefix}#{i}")

    Enum.each(
      ids,
      &(:ok =
          EDS.register(&1, %{
            type: "worker",
            capabilities: ["call-test"],
            agency_level: 1,
            status: "active"
          }))
    )

    on_exit(fn -> Enum.each(ids, &EDS.deregister/1) end)
    ids
  end

  test "the :signatories quorum rule passes at N assents and is never rejected by dissent (pure core)" do
    {:ok, p, _} =
      Pipeline.propose(:audit_call, %{"scope" => "global"}, "auditor:call",
        threshold: {:quorum, %{rule: :signatories, required: 3}},
        hold_veto: false
      )

    p =
      Enum.reduce(1..5, p, fn i, acc ->
        {:ok, acc, _} = Pipeline.position(acc, "d#{i}", :dissent)
        acc
      end)

    assert p.status == :open
    assert Pipeline.check(p) == :pending

    p =
      Enum.reduce(1..2, p, fn i, acc ->
        {:ok, acc, _} = Pipeline.position(acc, "s#{i}", :assent)
        acc
      end)

    assert p.status == :open

    {:ok, p, events} = Pipeline.position(p, "s3", :assent)
    assert p.status == :passed
    assert Enum.any?(events, &match?({"pipeline_resolved", %{result: :passed}}, &1))

    {:ok, q, _} =
      Pipeline.propose(:test, "s", "me",
        threshold: {:quorum, %{rule: :simple_majority, required: 3}}
      )

    q =
      Enum.reduce(1..3, q, fn i, acc ->
        {:ok, acc, _} = Pipeline.position(acc, "d#{i}", :dissent)
        acc
      end)

    assert q.status == :rejected
  end

  test "a plane with 9 voters needs 7 signatures: 6 leave the call open, dissent changes nothing, the 7th opens the audit once" do
    server = start_server()
    plane_id = uid("call-plane")
    {:ok, _} = Planes.create(%{id: plane_id, name: "call test plane"})
    voters = register_voters(9, "call-v")
    Enum.each(voters, &(:ok = Planes.add_binding(plane_id, %{"type" => "actor", "ref" => &1})))

    test = self()

    request_fn = fn scope, opts ->
      send(test, {:audit_requested, scope, opts})
      {:ok, "audit-test-1"}
    end

    opts = [server: server, request_fn: request_fn]
    scope = {:plane, plane_id}

    [s1, s2, s3, s4, s5, s6, s7, s8, s9] = voters

    for s <- [s1, s2, s3, s4, s5, s6] do
      assert {:ok, %{status: :open, required: 7, audit: nil}} = Call.sign(scope, s, opts)
    end

    {:ok, p} =
      PipelineServer.position(server, Call.open_call(scope, server: server).id, s8, :dissent)

    {:ok, p} = PipelineServer.position(server, p.id, s9, :dissent)
    assert p.status == :open
    refute_received {:audit_requested, _, _}

    assert {:ok, %{status: :passed, signatures: 7, audit: "audit-test-1"}} =
             Call.sign(scope, s7, opts)

    assert_received {:audit_requested, {:plane, ^plane_id}, req_opts}
    assert req_opts[:trigger].source == :vote
    assert req_opts[:kind] == :general_functioning

    assert {:ok, %{status: :open, signatures: 1, audit: nil, pipeline: new_id}} =
             Call.sign(scope, s8, opts)

    refute new_id == p.id
    refute_received {:audit_requested, _, _}
  end

  test "a signer outside the electorate is refused, and a too-small scope never opens a pipeline" do
    server = start_server()
    plane_id = uid("call-small")
    {:ok, _} = Planes.create(%{id: plane_id, name: "small plane"})
    voters = register_voters(3, "call-small-v")
    Enum.each(voters, &(:ok = Planes.add_binding(plane_id, %{"type" => "actor", "ref" => &1})))

    assert {:error, {:scope_too_small, 3, 7}} =
             Call.sign({:plane, plane_id}, hd(voters), server: server)

    assert Call.open_call({:plane, plane_id}, server: server) == nil
    members = for i <- 1..8, do: "call-elect-#{i}"
    [outsider] = register_voters(1, "call-out")

    assert {:error, {:not_in_scope, "global"}} =
             Call.sign(:global, outsider, server: server, members: members)

    assert {:ok, %{signatures: 1, required: 7}} =
             Call.sign(:global, "call-elect-1", server: server, members: members)
  end

  test "global scope: the electorate is the acting agentic directory; the threshold follows its size" do
    server = start_server()
    members = for i <- 1..24, do: "g-elect-#{i}"

    assert {:ok, %{required: 8}} =
             Call.sign(:global, "g-elect-1",
               server: server,
               members: members,
               request_fn: fn _, _ -> {:ok, "x"} end
             )
  end
end
