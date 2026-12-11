# SPDX-License-Identifier: AGPL-3.0-only
# Copyright (C) 2026 the elixir-crane authors. Additional terms under section 7 apply: see NOTICE.

defmodule Crane.Mandate.EconomicTest do
  @moduledoc false
  use ExUnit.Case, async: false

  alias Crane.Mandate
  alias Crane.Mandate.{Economic, Petition, Registry, Strength}

  setup do
    prior = Crane.VendorBudget.status()
    on_exit(fn -> restore(prior) end)
    :ok
  end

  defp restore(%{enabled: true, calls_remaining: n}) when is_integer(n) and n > 0,
    do: Crane.VendorBudget.arm(n)

  defp restore(_), do: Crane.VendorBudget.disarm()

  defp start_registry do
    table = :"economic_mandates_#{System.unique_integer([:positive])}"

    {:ok, pid} =
      start_supervised(
        {Registry, [name: nil, table: table, sweep: false, emitter: fn _, _, _ -> :ok end]},
        id: table
      )

    {pid, table}
  end

  defp holder, do: "economic-holder-#{System.unique_integer([:positive])}"

  describe "permit/0 is the whole economic decision" do
    test "armed with calls remaining permits; disarmed and exhausted refuse" do
      Crane.VendorBudget.arm(3, 60_000)
      assert Economic.permit() == :ok

      Crane.VendorBudget.disarm()
      assert {:error, {:economic, :manual}} = Economic.permit()
      Crane.VendorBudget.arm(1, 60_000)
      assert :ok = Crane.VendorBudget.check()
      assert {:error, {:economic, :exhausted}} = Economic.permit()
    end

    test "the source every economic mandate carries names the gate it was checked against" do
      assert Economic.source() == %{type: :economic, ref: "vendor_budget"}
    end
  end

  describe "grant/4" do
    test "armed: issues a live mandate with no pipeline and no voters" do
      {registry, table} = start_registry()
      who = holder()
      Crane.VendorBudget.arm(5, 60_000)

      assert {:ok, result} =
               Economic.grant(who, "vendor_model", %{"profile" => "default"}, registry: registry)

      assert result.pipeline == nil
      assert result.electorate == "economic"
      assert result.required == 0
      assert result.voters == []
      assert result.strength == :economic
      assert result.strength_rule =~ "no vote"
      assert is_binary(result.mandate)

      assert {:ok, %Mandate{id: id, source: %{type: :economic}}} =
               Registry.check("vendor_model", %{"profile" => "default"}, who, table: table)

      assert id == result.mandate
      assert {:error, :no_mandate} = Registry.check("shell_exec", %{}, who, table: table)
    end

    test "disarmed: refuses, and issues nothing at all" do
      {registry, table} = start_registry()
      who = holder()
      Crane.VendorBudget.disarm()

      assert {:error, {:economic, :manual}} =
               Economic.grant(who, "vendor_model", %{"profile" => "default"}, registry: registry)

      assert {:error, :no_mandate} =
               Registry.check("vendor_model", %{"profile" => "default"}, who, table: table)
    end

    test "the registry re-checks the gate: a hand-built economic source cannot mint one while disarmed" do
      {registry, table} = start_registry()
      who = holder()
      Crane.VendorBudget.disarm()

      attrs = %{
        action: "vendor_model",
        instance: %{},
        holder: who,
        source: %{type: :economic, ref: "vendor_budget"},
        cycle: %{type: :window, ref: nil},
        ttl_seconds: 600
      }

      assert {:error, {:economic, :manual}} = Registry.issue(registry, attrs)
      assert {:error, :no_mandate} = Registry.check("vendor_model", %{}, who, table: table)
      Crane.VendorBudget.arm(5, 60_000)
      assert {:ok, %Mandate{}} = Registry.issue(registry, attrs)
      assert {:ok, %Mandate{}} = Registry.check("vendor_model", %{}, who, table: table)
    end
  end

  describe "Petition.open routes by tier" do
    test "a routine vendor call opens no pipeline; a bespoke one opens a real vote" do
      who = holder()
      Crane.VendorBudget.arm(5, 60_000)

      assert Strength.for_action("vendor_model", %{}) == :economic

      assert {:ok, routine} =
               Petition.open(who, "vendor_model", %{}, cycle: %{type: :action, ref: "t"})

      assert routine.pipeline == nil
      assert routine.electorate == "economic"
      assert is_binary(routine.mandate)
      bespoke = %{"model" => "nobody-approved-this-model"}
      assert Strength.for_action("vendor_model", bespoke) == :qualified

      assert {:ok, vote} =
               Petition.open(who, "vendor_model", bespoke, cycle: %{type: :action, ref: "t"})

      assert is_binary(vote.pipeline)
      assert vote.strength == :qualified
    end

    test "a refusal by the economic system cannot be voted around: no pipeline is opened" do
      who = holder()
      Crane.VendorBudget.disarm()

      assert {:error, {:economic, :manual}} =
               Petition.open(who, "vendor_model", %{}, cycle: %{type: :action, ref: "t"})

      Crane.VendorBudget.arm(5, 60_000)

      assert {:ok, %{electorate: "economic"}} =
               Petition.open(who, "vendor_model", %{}, cycle: %{type: :action, ref: "t"})
    end
  end

  describe "the request_mandate tool tells the model which of the two happened" do
    test "granted immediately when armed; a budget refusal when not" do
      who = "economic-actor-#{System.unique_integer([:positive])}"
      job = "economic-job-#{System.unique_integer([:positive])}"
      Crane.ContextBuffer.register_job(job, %{goal: "t", actor_id: who})
      Crane.VendorBudget.arm(5, 60_000)

      params = %{
        "action" => "open",
        "for_action" => "vendor_model",
        "instance" => %{},
        "__job_id__" => job
      }

      assert {:ok, granted} = Crane.Tools.RequestMandate.execute(params)
      assert granted.granted == true
      assert granted.opened == false
      assert granted.note =~ "GRANTED immediately by the economic system"
      assert is_binary(granted.mandate)

      Crane.VendorBudget.disarm()
      assert {:error, :execution, msg} = Crane.Tools.RequestMandate.execute(params)
      assert msg =~ "refused by the economic system"
      assert msg =~ "no petition can open it"
    end
  end
end
