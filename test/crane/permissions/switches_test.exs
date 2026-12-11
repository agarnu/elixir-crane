# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Permissions.SwitchesTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.{ContextBuffer, Permissions}
  alias Crane.Mandate.{Gate, Registry, Strength}
  alias Crane.Permissions.{ChannelPolicy, Reach, Switches}

  setup do
    on_exit(fn ->
      Enum.each(Map.keys(Switches.all()), &Switches.clear/1)
      Application.delete_env(:crane, :carve_in_switches)
    end)

    :ok
  end

  defp job(actor, channel, extra \\ %{}) do
    id = "sw-#{System.unique_integer([:positive])}"

    ContextBuffer.register_job(
      id,
      Map.merge(%{goal: "switch test", actor_id: actor, channel: channel}, extra)
    )

    id
  end

  describe "the declaration" do
    test "every switch covers only known reach classes, and every class has a strength" do
      for {name, %{classes: classes, default: default}} <- Switches.all() do
        assert default in [:on, :off], "#{name} default"
        assert classes != [], "#{name} covers nothing"

        for c <- classes do
          assert Reach.known?(c), "#{name} names unknown class #{inspect(c)}"
        end
      end

      assert Strength.unmapped_classes() == []
    end

    test "a tool-scoped switch does not hide the other tools that share its class (vendor_model keeps :network_egress)" do
      profile = ChannelPolicy.profile("engineer")

      refute match?(
               {:deny, {:switched_off, _}},
               Permissions.static_decision(profile, "vendor_model")
             )

      refute match?(
               {:deny, {:switched_off, _}},
               Permissions.static_decision(profile, "anthropic_api")
             )
    end

    test "the four new ceiling classes are :trusted, and the floor is not a switch" do
      for c <- [
            :script_exec_sandboxed,
            :script_exec_foreign_runtime,
            :script_publish,
            :code_change_proposal
          ] do
        assert Reach.tier_of(c) == :trusted
      end

      assert Switches.switches_for_class(:credential) == []
      assert Switches.switches_for_class(:vendor_onboarding) == []
    end

    test "the documented defaults hold" do
      off =
        Switches.all()
        |> Enum.filter(fn {_, s} -> s.default == :off end)
        |> Enum.map(&elem(&1, 0))
        |> Enum.sort()

      assert off == [
               :code_build,
               :code_exec_unsandboxed,
               :codeact_network,
               :script_runtimes_other
             ]
    end
  end

  describe "resolution" do
    test "default, then boot config, then operator, then job — each layer wins over the one below" do
      assert Switches.state(:script_run) == :on

      Application.put_env(:crane, :carve_in_switches, %{script_run: :off})
      assert Switches.state(:script_run) == :off

      assert {:ok, %{state: :on, source: :operator}} = Switches.set(:script_run, :on, by: "test")
      assert Switches.state(:script_run) == :on

      j = job("a", nil)
      assert :ok = Switches.set_job_override(j, :script_run, :off)
      assert Switches.state(:script_run, j) == :off
      assert Switches.state(:script_run) == :on
      assert Switches.state(:script_run, job("b", nil)) == :on
    end

    test "an unknown switch is refused everywhere, never defaulted" do
      assert Switches.state(:no_such_switch) == {:error, :unknown_switch}
      assert Switches.state("no_such_switch") == {:error, :unknown_switch}
      assert Switches.set(:no_such_switch, :on) == {:error, :unknown_switch}

      assert Switches.set_job_override(job("a", nil), :no_such_switch, :on) ==
               {:error, :unknown_switch}

      assert Switches.set(:script_run, :maybe) == {:error, :bad_state}
    end

    test "blocking/2 reports the first off switch on the invocation's reach" do
      assert Switches.blocking([:code_exec_sandboxed, :llm_routed], nil, tool: "code_act") == nil

      assert Switches.blocking([:code_exec_sandboxed, :filesystem_write], nil, tool: "code_act") ==
               {:code_exec_unsandboxed, :filesystem_write}

      assert Switches.blocking([:code_exec, :process_exec], nil, tool: "code_act") == nil
      assert Switches.blocking([:filesystem_write], nil, tool: "file_write") == nil
      assert Switches.blocking([:network_egress], nil, tool: "vendor_model") == nil

      assert Switches.blocking([:network_egress], nil, tool: "code_act") ==
               {:codeact_network, :network_egress}

      assert {:ok, _} = Switches.set(:code_exec_sandboxed, :off, by: "test")

      assert Switches.blocking([:code_exec_sandboxed], nil, tool: "code_act") ==
               {:code_exec_sandboxed, :code_exec_sandboxed}
    end

    test "the snapshot names the source of every state" do
      snap = Switches.snapshot()
      assert length(snap) == map_size(Switches.all())

      assert %{name: :code_exec_unsandboxed, state: :off, source: :default} =
               Enum.find(snap, &(&1.name == :code_exec_unsandboxed))

      {:ok, _} = Switches.set(:code_exec_unsandboxed, :on, by: "test", reason: "probe")

      assert %{state: :on, source: :operator} =
               Enum.find(Switches.snapshot(), &(&1.name == :code_exec_unsandboxed))
    end
  end

  describe "Gate.decide/4" do
    test "a switched-off lock instance is denied on the INTERNAL identity, where every route is otherwise open" do
      j = job("orchestrator", nil)
      ctx = %{job_id: j, channel: nil, principal: "orchestrator"}
      params = %{"code" => "print(1)", "sandbox" => "none"}

      assert {:deny, {:switched_off, :code_exec_unsandboxed}, msg} =
               Gate.decide("code_act", params, ctx, record: false)

      assert msg =~ "no mandate, privilege or authority opens it"

      refute match?(
               {:deny, {:switched_off, _}, _},
               Gate.decide("code_act", %{"code" => "print(1)"}, ctx, record: false)
             )

      {:ok, _} = Switches.set(:code_exec_unsandboxed, :on, by: "test")

      refute match?(
               {:deny, {:switched_off, _}, _},
               Gate.decide("code_act", params, ctx, record: false)
             )
    end

    test "a live mandate does NOT open a switched-off capability; the same mandate does once the switch is on" do
      holder = "sw-holder-#{System.unique_integer([:positive])}"

      {:ok, m} =
        Registry.issue(%{
          action: "code_act",
          instance: %{"sandbox" => "none"},
          holder: holder,
          source: %{type: :authority, ref: "engineer"},
          cycle: %{type: :window, ref: nil},
          ttl_seconds: 600
        })

      on_exit(fn -> Registry.revoke(m.id, "test", "cleanup") end)

      j = job(holder, "engineer")
      ctx = %{job_id: j, channel: "engineer", principal: holder}
      params = %{"code" => "print(1)", "sandbox" => "none"}

      assert {:deny, {:switched_off, :code_exec_unsandboxed}, _} =
               Gate.decide("code_act", params, ctx, record: false)

      {:ok, _} = Switches.set(:code_exec_unsandboxed, :on, by: "test")
      assert {:allow, admissions} = Gate.decide("code_act", params, ctx, record: false)
      assert Enum.any?(admissions, &match?({:mandate, _}, &1))
    end

    test "a per-job override turns a capability on for THAT job only" do
      j_on = job("orchestrator", nil)
      j_other = job("orchestrator", nil)
      params = %{"code" => "print(1)", "sandbox" => "none"}

      :ok = Switches.set_job_override(j_on, :code_exec_unsandboxed, :on)

      refute match?(
               {:deny, {:switched_off, _}, _},
               Gate.decide(
                 "code_act",
                 params,
                 %{job_id: j_on, channel: nil, principal: "orchestrator"},
                 record: false
               )
             )

      assert {:deny, {:switched_off, _}, _} =
               Gate.decide(
                 "code_act",
                 params,
                 %{job_id: j_other, channel: nil, principal: "orchestrator"},
                 record: false
               )
    end

    test "a per-job override can also turn OFF a capability the deployment has on" do
      j = job("orchestrator", nil)
      :ok = Switches.set_job_override(j, :code_exec_sandboxed, :off)

      assert {:deny, {:switched_off, :code_exec_sandboxed}, _} =
               Gate.decide(
                 "code_act",
                 %{"code" => "print(1)"},
                 %{job_id: j, channel: nil, principal: "orchestrator"},
                 record: false
               )
    end
  end

  describe "Gate.require/4" do
    test "a governance action whose class is switched off is refused before any route" do
      {:ok, _} = Switches.set(:code_change_proposals, :off, by: "test")

      assert {:error, {:switched_off, :code_change_proposals}} =
               Gate.require("code_change:ratify", %{"proposal" => "cp-x"}, "engineer",
                 record: false
               )

      :ok = Switches.clear(:code_change_proposals)

      refute match?(
               {:error, {:switched_off, _}},
               Gate.require("code_change:ratify", %{"proposal" => "cp-x"}, "engineer",
                 record: false
               )
             )
    end
  end

  describe "Permissions.static_decision/2" do
    test "an off switch over a tool's BASE reach hides it from a channel that admits it by tier" do
      profile = ChannelPolicy.profile("engineer")
      assert {:allow, _} = Permissions.static_decision(profile, "file_write")

      {:ok, _} = Switches.set(:filesystem_write_scoped, :off, by: "test")

      assert {:deny, {:switched_off, :filesystem_write_scoped}} =
               Permissions.static_decision(profile, "file_write")

      :ok = Switches.clear(:filesystem_write_scoped)
      assert {:allow, _} = Permissions.static_decision(profile, "file_write")
    end

    test "an off switch over a LOCK instance does not hide the tool (the gate handles the instance)" do
      profile = ChannelPolicy.profile("engineer")
      assert {:allow, _} = Permissions.static_decision(profile, "code_act")
    end
  end

  describe "out of the tool layer's reach" do
    test "no tool module names the switches module" do
      dir = Path.join([File.cwd!(), "lib", "crane", "tools"])
      assert File.dir?(dir)

      offenders =
        dir
        |> File.ls!()
        |> Enum.filter(&String.ends_with?(&1, ".ex"))
        |> Enum.filter(fn f -> File.read!(Path.join(dir, f)) =~ "Permissions.Switches" end)

      assert offenders == [], "tools reaching the switches: #{inspect(offenders)}"
    end

    test "no reach class names a switch, so no manifest can declare the power to flip one" do
      refute Enum.any?(Map.keys(Reach.classes()), &(&1 in [:switch_control, :carve_in_control]))
    end

    test "the operator HTTP write surface refuses without the engineer bearer token" do
      conn =
        Plug.Test.conn(:post, "/operator/switches/script_run", Jason.encode!(%{"state" => "off"}))
        |> Plug.Conn.put_req_header("content-type", "application/json")
        |> Crane.Router.call(Crane.Router.init([]))

      assert conn.status == 401
      assert Switches.state(:script_run) == :on

      conn =
        Plug.Test.conn(:get, "/operator/switches") |> Crane.Router.call(Crane.Router.init([]))

      assert conn.status == 200
      assert %{"ok" => true, "switches" => [_ | _]} = Jason.decode!(conn.resp_body)
    end
  end
end
